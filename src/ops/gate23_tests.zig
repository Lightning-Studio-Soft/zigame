//! **Phase 23, "The AI art pipeline: Blender, driven by the agent", as a
//! headless scenario** (docs/ASSETS.md → "The art pipeline").
//!
//! With the fake Blender (`gate23/fixture.zig`), every door the CLI, the MCP
//! tools, `/blender` and the setup card share:
//!
//!   1. **Setup**: nothing found → `setup_blender` downloads the pinned
//!      release from a fake blender.org, refuses a wrong checksum keeping
//!      nothing, unpacks the right one into zigame's per-user tools folder
//!      (never onto PATH), writes and enables zigame's add-on in Blender's
//!      user scripts, and `blender_status` then says found, the version, the
//!      add-on.
//!   2. **The approvals**: `blender_run` asks the person (it is code outside
//!      the Lua sandbox), is refused in an untrusted project and by a
//!      read-only turn; `setup_blender` is the person's and never a tool.
//!   3. **Run, render, export**: a script against `art/hero.blend` runs
//!      headless with autoexec off and answers what it returned; views come
//!      back as PNGs under `.zigame/blender/`; an export lands in `assets/`
//!      as a model the engine imports.
//!   4. **Export on save**: a `.blend` saved under `art/` reaches its
//!      `assets/` twin through the watcher, with or without a sidecar.
//!   5. **The stage checks**: mesh, rig and animation each answer numbers
//!      parsed from the script's JSON, and a Blender that fails answers why.
//!
//! With a REAL Blender (skipped when none is found): the pipeline builds a
//! stylized character from a parameter set, rigs it, keys two clips, exports
//! it, and the engine's own loader reads back a skinned model with both clips
//! — every check green. The renders are the live drive's captures.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const blender_ops = @import("blender_ops.zig");
const art_ops = @import("art_ops.zig");
const fixture = @import("gate23/fixture.zig");
const discover = @import("../blender/discover.zig");
const install = @import("../blender/install.zig");
const addon = @import("../blender/addon.zig");
const scripts = @import("../blender/scripts.zig");
const mcp_tools = @import("../mcp/tools.zig");
const project_mod = @import("../project/project.zig");
const gltf = @import("../assets/gltf.zig");
const png = @import("../image/png.zig");

const Session = ops_mod.Session;
const Dir = std.Io.Dir;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// **A sandboxed machine**: a project, an empty PATH folder, a folder for the
/// fully equipped fake Blender, the per-user tools folder an install goes to,
/// and the per-user config/data folders Blender's add-on and zigame's session
/// file live in — none of them a person's real ones.
const Sandbox = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    project: []u8,
    empty_path: []u8,
    bin: []u8,
    tools: []u8,
    app_data: []u8,
    home: []u8,

    fn init(name: []const u8) !Sandbox {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try allocator.dupe(u8, buffer[0..length]);
        errdefer allocator.free(root);
        const project = try std.fs.path.join(allocator, &.{ root, name });
        errdefer allocator.free(project);
        const empty_path = try std.fs.path.join(allocator, &.{ root, "empty-path" });
        errdefer allocator.free(empty_path);
        const bin = try std.fs.path.join(allocator, &.{ root, "bin" });
        errdefer allocator.free(bin);
        const tools = try std.fs.path.join(allocator, &.{ root, "LocalAppData", "zigame", "tools" });
        errdefer allocator.free(tools);
        const app_data = try std.fs.path.join(allocator, &.{ root, "AppData", "Roaming" });
        errdefer allocator.free(app_data);
        const home = try std.fs.path.join(allocator, &.{ root, "home" });
        errdefer allocator.free(home);
        try Dir.cwd().createDirPath(io, empty_path);
        try Dir.cwd().createDirPath(io, app_data);
        try Dir.cwd().createDirPath(io, home);
        var made = try project_mod.Project.createWithOptions(allocator, project, "empty", name, .{ .git = false });
        made.deinit();
        return .{ .tmp = tmp, .root = root, .project = project, .empty_path = empty_path, .bin = bin, .tools = tools, .app_data = app_data, .home = home };
    }

    fn deinit(self: *Sandbox) void {
        allocator.free(self.home);
        allocator.free(self.app_data);
        allocator.free(self.tools);
        allocator.free(self.bin);
        allocator.free(self.empty_path);
        allocator.free(self.project);
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// The environment Blender is looked for in: `path` (the empty folder, or
    /// `bin` with the fake in it), and the sandbox's per-user folders.
    fn env(self: *const Sandbox, path: []const u8) discover.Env {
        return .{
            .path = path,
            .home = self.home,
            .app_data = self.app_data,
            .local_app_data = self.app_data,
            .xdg_config_home = self.app_data,
            .xdg_data_home = self.app_data,
            .tools_dir = self.tools,
        };
    }

    fn open(self: *const Sandbox, path: []const u8) !*Session {
        return self.openWith(path, .{});
    }

    fn openWith(self: *const Sandbox, path: []const u8, options: Session.OpenOptions) !*Session {
        const session = try Session.openWith(allocator, io, self.project, options);
        errdefer session.deinit();
        try session.loadDefaultScene();
        session.blender_host = .{ .env = self.env(path), .synchronous_exports = true };
        return session;
    }

    fn exists(self: *const Sandbox, relative: []const u8) bool {
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&buffer, "{s}{c}{s}", .{ self.project, std.fs.path.sep, relative }) catch return false;
        return if (Dir.cwd().access(io, path, .{})) |_| true else |_| false;
    }

    fn write(self: *const Sandbox, relative: []const u8, data: []const u8) !void {
        const path = try std.fs.path.join(allocator, &.{ self.project, relative });
        defer allocator.free(path);
        if (std.fs.path.dirname(path)) |parent| try Dir.cwd().createDirPath(io, parent);
        try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
    }

    fn read(self: *const Sandbox, relative: []const u8) ![]u8 {
        const path = try std.fs.path.join(allocator, &.{ self.project, relative });
        defer allocator.free(path);
        return Dir.cwd().readFileAlloc(io, path, allocator, .limited(8 << 20));
    }
};

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) return;
    std.debug.print("expected \"{s}\" in: {s}\n", .{ needle, haystack });
    return error.TestExpectedContains;
}

fn tool(name: []const u8) ?api.Tool {
    for (api.tools) |row| {
        if (std.mem.eql(u8, row.name, name)) return row;
    }
    return null;
}

test "gate 23, setup: nothing found, a wrong checksum refused with nothing kept, then the pinned Blender installed for this user with zigame's add-on enabled" {
    var sandbox = try Sandbox.init("art");
    defer sandbox.deinit();
    const session = try sandbox.open(sandbox.empty_path);
    defer session.deinit();
    const ops = session.ops();

    // ─── Nothing on this machine; the status says so and what would fix it ──
    {
        var status = try ops.blenderStatus(allocator);
        defer status.deinit();
        try expect(!status.found);
        try expectEqual(api.BlenderSource.none, status.source);
        // Installable where this engine pins a Blender; macOS has none (a
        // person installs it from blender.org and `/Applications` is searched).
        try expectEqual(install.hostPin() != null, status.installable);
        try expectEqualStrings(install.pinned_version, status.pinned_version);
        try expect(std.mem.startsWith(u8, status.install_dir, sandbox.tools));
        try expectContains(status.problem, "Blender");
        try expectContains(status.problem, "/blender");
    }

    // ─── The download: the fake blender.org serves the fake release zip ────
    const archive = try fixture.fakeArchive(allocator, sandbox.root, .{});
    defer allocator.free(archive);
    var hex: [64]u8 = undefined;
    var top: [128]u8 = undefined;
    const pin = try fixture.pinOf(archive, fixture.default_version, fixture.fake_url, &hex, &top);
    var blender_org = fixture.FakeBlenderOrg{ .archive = archive };
    session.blender_host.fetcher = blender_org.fetcher();

    // A download whose SHA-256 is not the pinned one: refused before a byte is
    // unpacked, and the tools folder is as it was.
    var wrong = pin;
    wrong.sha256 = "00000000000000000000000000000000000000000000000000000000deadbeef";
    session.blender_host.pin = wrong;
    {
        var refused = try ops.setupBlender(allocator, .{});
        defer refused.deinit();
        try expect(!refused.installed);
        try expectContains(refused.refused, "SHA-256");
        try expectContains(refused.refused, "nothing was kept");
        try expectEqual(@as(usize, 1), blender_org.calls);
        const install_dir = try install.installDir(allocator, sandbox.tools);
        defer allocator.free(install_dir);
        try expect(if (Dir.cwd().access(io, install_dir, .{})) |_| false else |_| true);
    }

    // The right one: verified, unpacked under the per-user tools folder, the
    // executable answers the pinned version, and the add-on is written into
    // Blender's user scripts for that version — with a startup script that
    // enables it. PATH is untouched (the sandbox's stays empty).
    session.blender_host.pin = pin;
    {
        var done = try ops.setupBlender(allocator, .{});
        defer done.deinit();
        if (!done.installed) std.debug.print("setup refused: {s}\n", .{done.refused});
        try expect(done.installed);
        try expectEqualStrings(fixture.default_version, done.version);
        try expect(std.mem.startsWith(u8, done.executable, sandbox.tools));
        try expectContains(done.proof, "SHA-256");
        try expect(done.addon_installed);
        try expectEqual(@as(usize, 2), blender_org.calls);
        // The add-on and the startup script, at Blender's own user scripts path
        // for that major.minor, byte for byte the engine's.
        const scripts_dir = (try addon.userScriptsDir(allocator, sandbox.env(sandbox.empty_path), "5.2")).?;
        defer allocator.free(scripts_dir);
        // Under the sandbox either way: `APPDATA`/`XDG_CONFIG_HOME`, or on macOS
        // `~/Library/Application Support` (`addon.userScriptsDir`).
        try expect(std.mem.startsWith(u8, scripts_dir, if (@import("builtin").os.tag == .macos) sandbox.home else sandbox.app_data));
        try expectEqualStrings(scripts_dir, done.addon_dir);
        const written = try std.fs.path.join(allocator, &.{ scripts_dir, "addons", addon.module_name, "__init__.py" });
        defer allocator.free(written);
        const bytes = try Dir.cwd().readFileAlloc(io, written, allocator, .limited(1 << 20));
        defer allocator.free(bytes);
        try expectEqualStrings(scripts.addon_init, bytes);
        const startup = try std.fs.path.join(allocator, &.{ scripts_dir, "startup", addon.startup_file });
        defer allocator.free(startup);
        try Dir.cwd().access(io, startup, .{});
        try expect(addon.isInstalled(io, scripts_dir));
    }
    var entries = try Dir.cwd().openDir(io, sandbox.empty_path, .{ .iterate = true });
    defer entries.close(io);
    var walk = entries.iterate();
    try expect((try walk.next(io)) == null);

    // ─── Found now: in zigame's tools folder, with its version and add-on ──
    {
        var status = try ops.blenderStatus(allocator);
        defer status.deinit();
        try expect(status.found);
        try expectEqual(api.BlenderSource.zigame_tools, status.source);
        try expectEqualStrings(fixture.default_version, status.version);
        try expect(status.addon_installed);
        try expect(!status.connected);
        try expectEqualStrings("", status.problem);
    }
    // A second setup finds it and downloads nothing.
    {
        var again = try ops.setupBlender(allocator, .{});
        defer again.deinit();
        try expect(again.installed and again.already);
        try expectEqual(@as(usize, 2), blender_org.calls);
    }
}

test "gate 23, the approvals: blender_run asks and is refused untrusted and read-only; setup is the person's; every door has a row" {
    // The rows: a script is code outside the Lua sandbox.
    const run = tool("blender_run") orelse return error.NoTool;
    try expect(run.mutates and run.requires_user_interaction);
    try expect(mcp_tools.mutates("blender_run"));
    try expect(mcp_tools.mutates("blender_export"));
    try expect(!mcp_tools.mutates("blender_status"));
    try expect(!mcp_tools.mutates("art_check_mesh"));
    try expect(!mcp_tools.mutates("art_check_rig"));
    try expect(!mcp_tools.mutates("art_check_animation"));
    try expect(!mcp_tools.mutates("blender_render"));
    try expect(tool("setup_blender") == null);
    var forbidden = false;
    for (api.forbidden_tool_names) |name| {
        if (std.mem.eql(u8, name, "setup_blender")) forbidden = true;
    }
    try expect(forbidden);
    // (Every door's `/` row is `editor/slash_commands_tests.zig`'s to hold:
    // a tool with neither a row nor a reasoned exclusion fails there.)

    // An untrusted project: a script never runs, whoever asks; the answer
    // says who can change that.
    var sandbox = try Sandbox.init("untrusted");
    defer sandbox.deinit();
    const fake = try fixture.writeFakeBlender(allocator, sandbox.bin, .{});
    defer allocator.free(fake);
    const session = try sandbox.openWith(sandbox.bin, .{ .trusted = false });
    defer session.deinit();
    {
        var refused = try session.ops().blenderRun(allocator, .{ .script = "zigame.result(1)", .file = "art/hero.blend" });
        defer refused.deinit();
        try expect(!refused.ok);
        try expectContains(refused.refused, "not trusted");
        try expectContains(refused.refused, "Trust this project");
    }
    const calls = try fixture.blenderCalls(allocator, sandbox.bin);
    defer allocator.free(calls);
    try expect(std.mem.indexOf(u8, calls, "--background") == null);
    // A read-only turn (the engine's own gate) refuses it before it runs.
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var refused_out: std.Io.Writer.Allocating = .init(allocator);
    defer refused_out.deinit();
    var refused_json: std.json.Stringify = .{ .writer = &refused_out.writer };
    var problem: []const u8 = "";
    const gate = mcp_tools.ToolGate{ .ctx = undefined, .refuses = struct {
        fn refuses(_: *anyopaque, name: []const u8) bool {
            return mcp_tools.mutates(name);
        }
    }.refuses };
    try mcp_tools.call(.{ .arena = arena_state.allocator(), .io = io, .ops = session.ops(), .project_dir = sandbox.project, .gate = gate }, "blender_run", null, &refused_json, &problem);
    try expectContains(refused_out.written(), "read-only turn");
}

test "gate 23, run, render, export: a script answers what it returned, views come back as PNGs, an export lands in assets/ as a model the engine reads" {
    var sandbox = try Sandbox.init("hero");
    defer sandbox.deinit();
    const fake = try fixture.writeFakeBlender(allocator, sandbox.bin, .{});
    defer allocator.free(fake);
    const session = try sandbox.open(sandbox.bin);
    defer session.deinit();
    const ops = session.ops();
    try sandbox.write("art/hero.blend", "BLENDER-v502 (a stand-in)");

    // ─── Run: a script with parameters, headless, autoexec off ─────────────
    {
        var ran = try ops.blenderRun(allocator, .{ .script = "zigame.result(zigame.params)", .params_json = "{\"height\":1.8,\"name\":\"Hero\"}", .file = "art/hero.blend" });
        defer ran.deinit();
        if (!ran.ok) std.debug.print("run failed: {s} / {s}\n", .{ ran.refused, ran.stderr });
        try expect(ran.ok);
        try expectEqual(@as(i32, 0), ran.exit_code);
        try expectEqual(api.BlenderMode.background, ran.mode);
        // The fake echoes params.json: the parameters reached the script.
        try expectContains(ran.result_json, "1.8");
        try expectContains(ran.result_json, "Hero");
        try expectEqualStrings("art/hero.blend", ran.file);
    }
    {
        const calls = try fixture.blenderCalls(allocator, sandbox.bin);
        defer allocator.free(calls);
        try expectContains(calls, "--background");
        try expectContains(calls, "--disable-autoexec");
        try expectContains(calls, "--python-exit-code");
        try expectContains(calls, "--python");
        try expectContains(calls, "hero.blend");
        try expectContains(calls, "--kind run");
    }
    // A shipped stage: the job's script is the engine's own, and the fake
    // echoes its parameters back.
    {
        var staged = try ops.blenderRun(allocator, .{ .stage = "base_mesh", .params_json = "{\"height\":1.7}", .file = "art/hero.blend" });
        defer staged.deinit();
        try expect(staged.ok);
        try expectEqualStrings("base_mesh", staged.stage);
        try expectContains(staged.result_json, "1.7");
    }
    // A stage that does not exist is refused with the list.
    {
        var unknown = try ops.blenderRun(allocator, .{ .stage = "no_such_stage", .file = "art/hero.blend" });
        defer unknown.deinit();
        try expect(!unknown.ok);
        try expectContains(unknown.refused, "no_such_stage");
        try expectContains(unknown.refused, "base_mesh");
    }
    // Neither a script nor a stage: refused.
    {
        var empty = try ops.blenderRun(allocator, .{ .file = "art/hero.blend" });
        defer empty.deinit();
        try expect(!empty.ok);
        try expectContains(empty.refused, "script");
    }
    // A file outside art/ (or climbing out) is refused.
    {
        var outside = try ops.blenderRun(allocator, .{ .script = "pass", .file = "../elsewhere.blend" });
        defer outside.deinit();
        try expect(!outside.ok);
        try expectContains(outside.refused, "art/");
    }

    // ─── Render: two views to PNGs under .zigame/blender/ ─────────────────
    {
        var rendered = try ops.blenderRender(allocator, .{ .file = "art/hero.blend", .views = &.{ "front", "three_quarter" } });
        defer rendered.deinit();
        if (!rendered.ok) std.debug.print("render failed: {s} / {s}\n", .{ rendered.refused, rendered.stderr });
        try expect(rendered.ok);
        try expectEqual(@as(usize, 2), rendered.paths.len);
        try expectContains(rendered.paths[0], ".zigame/blender/renders/hero/front.png");
        try expectContains(rendered.paths[1], "three_quarter.png");
        for (rendered.paths) |path| {
            const bytes = try sandbox.read(path);
            defer allocator.free(bytes);
            var decoded = try png.decode(allocator, bytes);
            defer decoded.deinit(allocator);
            try expectEqual(@as(u32, 4), decoded.width);
        }
    }
    // A view nobody knows is refused before Blender runs.
    {
        var bad = try ops.blenderRender(allocator, .{ .file = "art/hero.blend", .views = &.{"sideways"} });
        defer bad.deinit();
        try expect(!bad.ok);
        try expectContains(bad.refused, "sideways");
    }

    // ─── Export: glTF into assets/, imported by the engine's own loader ────
    {
        var exported = try ops.blenderExport(allocator, .{ .file = "art/hero.blend" });
        defer exported.deinit();
        if (!exported.ok) std.debug.print("export failed: {s} / {s}\n", .{ exported.refused, exported.stderr });
        try expect(exported.ok);
        try expectEqualStrings("assets/models/hero.glb", exported.asset_path);
        try expect(exported.bytes > 0);
        try expectEqual(@as(u32, 1), exported.primitives);
        try expect(sandbox.exists("assets/models/hero.glb"));
        // What the engine reads is what the export answers.
        const bytes = try sandbox.read("assets/models/hero.glb");
        defer allocator.free(bytes);
        var model = try gltf.parse(allocator, bytes, null, null);
        defer model.deinit();
        try expectEqual(@as(usize, 1), model.primitives.len);
    }
    // To a chosen path, under assets/ only.
    {
        var elsewhere = try ops.blenderExport(allocator, .{ .file = "art/hero.blend", .to = "assets/characters/knight.glb" });
        defer elsewhere.deinit();
        try expect(elsewhere.ok);
        try expectEqualStrings("assets/characters/knight.glb", elsewhere.asset_path);
        try expect(sandbox.exists("assets/characters/knight.glb"));
        var outside = try ops.blenderExport(allocator, .{ .file = "art/hero.blend", .to = "scenes/hero.glb" });
        defer outside.deinit();
        try expect(!outside.ok);
        try expectContains(outside.refused, "assets/");
    }
    // The status lists the art files with their twins.
    {
        var status = try ops.blenderStatus(allocator);
        defer status.deinit();
        try expect(status.found);
        try expectEqual(api.BlenderSource.path, status.source);
        try expectEqual(@as(usize, 1), status.art.len);
        try expectEqualStrings("art/hero.blend", status.art[0].path);
        try expectEqualStrings("assets/models/hero.glb", status.art[0].exports_to);
        try expect(status.art[0].exported);
    }
}

test "gate 23, export on save: a .blend saved under art/ reaches its assets/ twin through the watcher, by convention or by its sidecar" {
    var sandbox = try Sandbox.init("watch");
    defer sandbox.deinit();
    const fake = try fixture.writeFakeBlender(allocator, sandbox.bin, .{});
    defer allocator.free(fake);
    const session = try sandbox.open(sandbox.bin);
    defer session.deinit();

    // By convention: art/<name>.blend -> assets/models/<name>.glb.
    try sandbox.write("art/golem.blend", "BLENDER-v502");
    art_ops.onArtChanged(session, "art/golem.blend", .created);
    try expect(sandbox.exists("assets/models/golem.glb"));

    // By its sidecar: art/<name>.blend.export.json names the twin.
    try sandbox.write("art/wisp.blend.export.json", "{\"to\":\"assets/enemies/wisp.glb\"}");
    try sandbox.write("art/wisp.blend", "BLENDER-v502");
    art_ops.onArtChanged(session, "art/wisp.blend", .modified);
    try expect(sandbox.exists("assets/enemies/wisp.glb"));
    try expect(!sandbox.exists("assets/models/wisp.glb"));

    // Not a .blend, or a deletion: nothing runs.
    const before = try fixture.blenderCalls(allocator, sandbox.bin);
    defer allocator.free(before);
    try sandbox.write("art/notes.txt", "reference");
    art_ops.onArtChanged(session, "art/notes.txt", .created);
    art_ops.onArtChanged(session, "art/golem.blend", .deleted);
    const after = try fixture.blenderCalls(allocator, sandbox.bin);
    defer allocator.free(after);
    try expectEqualStrings(before, after);

    // Through the real watcher: `art/` is a watched folder.
    const watcher = session.watcher orelse return error.NoWatcher;
    watcher.scanOnce();
    try sandbox.write("art/ogre.blend", "BLENDER-v502");
    watcher.scanOnce();
    watcher.scanOnce();
    session.applyFileChanges();
    try expect(sandbox.exists("assets/models/ogre.glb"));
}

test "gate 23, the stage checks: mesh, rig and animation answer numbers from the script's JSON, and a Blender that fails answers why" {
    var sandbox = try Sandbox.init("checks");
    defer sandbox.deinit();
    const fake = try fixture.writeFakeBlender(allocator, sandbox.bin, .{
        .mesh_json =
        \\{"ok": false, "object": "Hero", "triangles": 31000, "budget": 20000, "quads": 15000, "ngons": 3,
        \\ "non_manifold_edges": 7, "loose_parts": 2, "symmetry": {"axis": "x", "mean_error": 0.01, "max_error": 0.08, "tolerance": 0.005},
        \\ "has_uvs": false, "materials": 1, "bounds": {"min": [-0.4,-0.2,0], "max": [0.4,0.2,1.8], "height": 1.8},
        \\ "findings": [{"severity": "err", "message": "31000 triangles, over the budget of 20000"},
        \\              {"severity": "err", "message": "7 non-manifold edges"},
        \\              {"severity": "warn", "message": "2 loose parts"}]}
        ,
    });
    defer allocator.free(fake);
    const session = try sandbox.open(sandbox.bin);
    defer session.deinit();
    const ops = session.ops();
    try sandbox.write("art/hero.blend", "BLENDER-v502");

    {
        var mesh = try ops.artCheck(allocator, .mesh, .{ .file = "art/hero.blend" });
        defer mesh.deinit();
        try expectEqual(api.ArtCheckKind.mesh, mesh.kind);
        try expect(!mesh.ok);
        try expectContains(mesh.report_json, "\"triangles\": 31000");
        try expectEqual(@as(usize, 3), mesh.findings.len);
        try expectEqual(api.Severity.err, mesh.findings[0].severity);
        try expectContains(mesh.findings[0].message, "31000 triangles");
        try expectEqual(api.Severity.warn, mesh.findings[2].severity);
        try expectEqualStrings("art/hero.blend", mesh.findings[0].path.?);
    }
    {
        var rig = try ops.artCheck(allocator, .rig, .{ .file = "art/hero.blend" });
        defer rig.deinit();
        try expect(rig.ok);
        try expectContains(rig.report_json, "\"max_influences\": 4");
        try expectEqual(@as(usize, 3), rig.renders.len);
        try expectContains(rig.renders[0], ".zigame/blender/checks/hero/rig/arms_up.png");
        try expect(sandbox.exists(rig.renders[0]));
        try expectEqual(@as(usize, 0), rig.findings.len);
    }
    {
        var animation = try ops.artCheck(allocator, .animation, .{ .file = "art/hero.blend" });
        defer animation.deinit();
        try expect(animation.ok);
        try expectContains(animation.report_json, "\"name\": \"walk\"");
        try expectContains(animation.report_json, "\"foot_slide\": 0.012");
    }
    // The argv named the check's kind, and the script the engine shipped.
    {
        const calls = try fixture.blenderCalls(allocator, sandbox.bin);
        defer allocator.free(calls);
        try expectContains(calls, "--kind check_mesh");
        try expectContains(calls, "--kind check_rig");
        try expectContains(calls, "--kind check_animation");
    }
    // A Blender that fails: not ok, its exit code, its stderr.
    try fixture.makeFail(allocator, sandbox.bin);
    {
        var failed = try ops.artCheck(allocator, .mesh, .{ .file = "art/hero.blend" });
        defer failed.deinit();
        try expect(!failed.ok);
        try expectEqual(@as(i32, 1), failed.exit_code);
        try expectContains(failed.stderr, "fake blender failed");
        try expectEqual(@as(usize, 1), failed.findings.len);
        try expectContains(failed.findings[0].message, "exit 1");
    }
    try fixture.clearFail(allocator, sandbox.bin);
    // A file that is not there: refused before Blender runs.
    {
        var missing = try ops.artCheck(allocator, .mesh, .{ .file = "art/nobody.blend" });
        defer missing.deinit();
        try expect(!missing.ok);
        try expectContains(missing.refused, "art/nobody.blend");
    }
}

// ─── The real thing ─────────────────────────────────────────────────────────

/// A real Blender on this machine, found as the editor finds one (PATH,
/// Program Files, zigame's per-user tools folder, …); null when there is
/// none. Caller frees the path.
fn realBlender() !?discover.Found {
    var env = try discover.ProcessEnv.init(allocator);
    defer env.deinit();
    return discover.find(allocator, io, env.env());
}

test "gate 23, live: from a parameter set, the pipeline builds a stylized character, rigs it, keys two clips and exports a skinned model with both — every check green" {
    var found = (try realBlender()) orelse return error.SkipZigTest;
    defer found.deinit(allocator);
    if (std.mem.indexOf(u8, found.path, "zig-cache") != null) return error.SkipZigTest;

    var sandbox = try Sandbox.init("live");
    defer sandbox.deinit();
    const session = try Session.open(allocator, io, sandbox.project);
    defer session.deinit();
    try session.loadDefaultScene();
    session.blender_host = .{ .synchronous_exports = true };
    const ops = session.ops();
    {
        var status = try ops.blenderStatus(allocator);
        defer status.deinit();
        try expect(status.found);
        std.debug.print("\nlive Blender {s} at {s} ({s})\n", .{ status.version, status.executable, @tagName(status.source) });
    }

    // The whole character in one stage: base mesh from the parameters,
    // retopology, UVs, colour-ID materials, the rig with automatic weights,
    // the idle and walk clips — saved as art/hero.blend.
    const params =
        \\{"name": "Hero", "height": 1.75, "head_size": 0.26, "shoulder_width": 0.44, "hip_width": 0.34,
        \\ "arm_length": 0.62, "leg_length": 0.85, "limb_thickness": 0.07, "triangle_budget": 12000,
        \\ "colors": {"skin": [0.95, 0.76, 0.62], "top": [0.2, 0.35, 0.8], "bottom": [0.15, 0.15, 0.2], "shoes": [0.1, 0.1, 0.1], "hair": [0.25, 0.14, 0.08]}}
    ;
    {
        var built = try ops.blenderRun(allocator, .{ .stage = "character", .params_json = params, .file = "art/hero.blend" });
        defer built.deinit();
        if (!built.ok) std.debug.print("character stage failed (exit {d}):\n{s}\n{s}\n", .{ built.exit_code, built.stdout, built.stderr });
        try expect(built.ok);
        std.debug.print("character: {s}\n", .{built.result_json});
        try expect(sandbox.exists("art/hero.blend"));
    }
    // Green means ok AND nothing found: the first live drive on 5.2.2 came
    // back ok with a finding on every check — "3 loose parts" (the arms as
    // islands), "1 vertices' weights do not sum to 1" and "planted feet slide
    // 0.066 m/s" — each a stage fixed since (a clavicle, normalise last, the
    // root following the planted foot's arc).
    inline for (.{ api.ArtCheckKind.mesh, api.ArtCheckKind.rig, api.ArtCheckKind.animation }) |kind| {
        var checked = try ops.artCheck(allocator, kind, .{ .file = "art/hero.blend", .triangle_budget = 12000 });
        defer checked.deinit();
        std.debug.print("{s} check: {s}\n", .{ @tagName(kind), checked.report_json });
        for (checked.findings) |finding| std.debug.print("  {s}: {s}\n", .{ @tagName(finding.severity), finding.message });
        if (!checked.ok) std.debug.print("  stderr: {s}\n", .{checked.stderr});
        try expect(checked.ok);
        // Nothing found, but for the rig's sweep noting as an info what
        // CharLab's grades call fair, not good (the ankle keeps 84 % of its
        // volume bent 30 degrees): docs/ASSETS.md -> "The stage checks".
        for (checked.findings) |finding| try expect(kind == .rig and finding.severity == .info);
        // The contact sheet, then the six worst poses.
        if (kind == .rig) try expectEqual(@as(usize, 7), checked.renders.len);
    }
    // One piece, and no `.blend1` beside the source (the watcher reads art/).
    {
        var mesh = try ops.artCheck(allocator, .mesh, .{ .file = "art/hero.blend" });
        defer mesh.deinit();
        try expectContains(mesh.report_json, "\"loose_parts\": 1");
    }
    try expect(!sandbox.exists("art/hero.blend1"));
    var exported = try ops.blenderExport(allocator, .{ .file = "art/hero.blend" });
    defer exported.deinit();
    if (!exported.ok) std.debug.print("export failed: {s}\n{s}\n", .{ exported.refused, exported.stderr });
    try expect(exported.ok);
    try expect(exported.skins >= 1);
    try expectEqual(@as(u32, 2), exported.animations);
    const bytes = try sandbox.read(exported.asset_path);
    defer allocator.free(bytes);
    var model = try gltf.parse(allocator, bytes, null, null);
    defer model.deinit();
    try expect(model.skins.len >= 1);
    try expectEqual(@as(usize, 2), model.animations.len);
    var names: [2][]const u8 = .{ model.animations[0].name, model.animations[1].name };
    std.mem.sort([]const u8, &names, {}, struct {
        fn lessThan(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.lessThan(u8, left, right);
        }
    }.lessThan);
    try expectEqualStrings("idle", names[0]);
    try expectEqualStrings("walk", names[1]);
    // The engine's check finds nothing wrong with the scene that shows it.
    _ = try ops.spawn(.{ .name = "Hero", .components_json = "{\"Transform\":{\"position\":[0,0,0]},\"MeshRenderer\":{\"mesh\":\"assets/models/hero.glb\"},\"Animator\":{\"clip\":\"idle\"}}" });
    const report = try ops.check(allocator);
    defer Session.freeCheckResult(allocator, report);
    for (report.diagnostics) |item| {
        if (item.severity == .err) std.debug.print("check: {s}: {s}\n", .{ item.path orelse "", item.message });
    }
    try expect(report.ok);
    if (builtin.os.tag == .windows) std.debug.print("live gate passed on Windows\n", .{});
}
