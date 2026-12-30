//! `tools/graph` on a small tree written for the test: one capability with
//! all its doors, one with a door left out, a tier root, a test file reached
//! only through another file's `test {}` block, one no root reaches, one
//! reached only through a named test, and two docs.
const std = @import("std");
const cli = @import("cli.zig");
const index_mod = @import("index.zig");

const gpa = std.testing.allocator;
const io = std.testing.io;

const fixture = [_][2][]const u8{
    .{
        "build.zig",
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    _ = b.path("src/core.zig");
        \\    _ = b.path("src/engine.zig");
        \\    _ = b.path("tools/t/t_tests.zig");
        \\}
        \\
    },
    .{ ".zigversion", "0.17.0-dev\n" },
    .{
        "src/CLAUDE.md",
        \\# src/
        \\
        \\## Where to read: subsystem, doc, source
        \\
        \\| Subsystem | Read | Source |
        \\| --- | --- | --- |
        \\| The ops layer and its doors | docs/COMMANDS.md | `src/ops/`, `src/cli/` |
        \\| Networking: the wire | docs/NETWORKING.md → "The wire" | `src/net/` |
        \\
    },
    .{
        "src/core.zig",
        \\//! The core tier.
        \\pub const ops = struct {
        \\    pub const session = @import("ops/ops.zig");
        \\};
        \\
        \\test {
        \\    @import("std").testing.refAllDecls(@This());
        \\    inline for (.{ops}) |namespace| {
        \\        inline for (@typeInfo(namespace).@"struct".decl_names) |name| {
        \\            _ = @field(namespace, name);
        \\        }
        \\    }
        \\    _ = @import("net/wire.zig");
        \\}
        \\
    },
    .{
        "src/engine.zig",
        \\pub const core = @import("core.zig");
        \\pub const slash = @import("editor/slash_commands.zig");
        \\
        \\test {
        \\    @import("std").testing.refAllDecls(@This());
        \\    _ = @import("mcp/tools.zig");
        \\    _ = @import("cli/commands.zig");
        \\}
        \\
        \\test "gpu: the named way in" {
        \\    _ = @import("gpu/named_only.zig");
        \\}
        \\
    },
    .{
        "src/ops/ops.zig",
        \\const std = @import("std");
        \\const tick_ops = @import("tick_ops.zig");
        \\const settings_ops = @import("settings_ops.zig");
        \\pub const api = @import("api.zig");
        \\
        \\/// The live project and its world.
        \\pub const Session = struct {
        \\    frame: u64 = 0,
        \\
        \\    /// Advance the world by real time.
        \\    pub const advance = tick_ops.advance;
        \\
        \\    pub fn ops(self: *Session) api.Ops {
        \\        _ = self;
        \\        return .{ .ctx = undefined, .vtable = &vtable };
        \\    }
        \\};
        \\
        \\const vtable: api.Ops.VTable = .{
        \\    .setTheme = settings_ops.opSetTheme,
        \\    .getTheme = settings_ops.opGetTheme,
        \\};
        \\
        \\test {
        \\    _ = @import("ops_tests.zig");
        \\    _ = @import("tick_ops.zig");
        \\    _ = @import("settings_ops_tests.zig");
        \\}
        \\
    },
    .{
        "src/ops/tick_ops.zig",
        \\const Session = @import("ops.zig").Session;
        \\
        \\/// Step the simulation; returns the frames run.
        \\pub fn advance(self: *Session, real_seconds: f64) u32 {
        \\    _ = self;
        \\    _ = real_seconds;
        \\    return 1;
        \\}
        \\
        \\test "advance runs one frame" {}
        \\
        \\test {
        \\    _ = @import("tick_ops_tests.zig");
        \\}
        \\
    },
    .{
        "src/ops/tick_ops_tests.zig",
        \\const tick_ops = @import("tick_ops.zig");
        \\
        \\test "tick: advance by a second" {
        \\    _ = tick_ops.advance;
        \\}
        \\
        \\test "tick: a zero step" {}
        \\
    },
    .{
        "src/ops/settings_ops.zig",
        \\const api = @import("api.zig");
        \\
        \\/// Restyle every screen.
        \\pub fn opSetTheme(ctx: *anyopaque, request: api.SetThemeRequest) api.Error!void {
        \\    _ = ctx;
        \\    _ = request;
        \\}
        \\
        \\pub fn opGetTheme(ctx: *anyopaque) api.Error!void {
        \\    _ = ctx;
        \\}
        \\
    },
    .{
        "src/ops/settings_ops_tests.zig",
        \\const ops = @import("ops.zig");
        \\
        \\test "set_theme writes the preset" {
        \\    var session: ops.Session = .{};
        \\    try session.ops().setTheme(.{});
        \\}
        \\
    },
    .{
        "src/ops/ops_tests.zig",
        \\const ops = @import("ops.zig");
        \\
        \\test "theme: through the ops door" {
        \\    var session: ops.Session = .{};
        \\    try session.ops().setTheme(.{ .preset = "pixel" });
        \\}
        \\
        \\test "advance through the session" {
        \\    _ = ops.Session.advance;
        \\}
        \\
    },
    .{
        "src/ops/api.zig",
        \\pub const SetThemeRequest = struct { preset: []const u8 = "" };
        \\pub const Error = error{Failed};
        \\
        \\pub const Ops = struct {
        \\    ctx: *anyopaque,
        \\    vtable: *const VTable,
        \\
        \\    pub const VTable = struct {
        \\        setTheme: *const fn (ctx: *anyopaque, request: SetThemeRequest) Error!void,
        \\        getTheme: *const fn (ctx: *anyopaque) Error!void,
        \\    };
        \\
        \\    pub fn setTheme(self: Ops, request: SetThemeRequest) Error!void {
        \\        return self.vtable.setTheme(self.ctx, request);
        \\    }
        \\
        \\    pub fn getTheme(self: Ops) Error!void {
        \\        return self.vtable.getTheme(self.ctx);
        \\    }
        \\
        \\    pub fn setPlayState(self: Ops) Error!void {
        \\        _ = self;
        \\    }
        \\};
        \\
        \\pub const tools = @import("api/tools_game.zig").rows;
        \\
    },
    .{
        "src/ops/api/tools_game.zig",
        \\pub const rows = [_]Tool{
        \\    .{ .name = "set_theme", .description = "Restyle the whole UI from one sheet. Widgets follow it at once.", .mutates = true },
        \\    .{ .name = "get_theme", .description = "The project's theme." },
        \\    .{ .name = "select", .description = "Select entities in the scene." },
        \\};
        \\const Tool = struct { name: []const u8, description: []const u8, mutates: bool = false };
        \\
    },
    .{
        "src/mcp/tools.zig",
        \\const settings_tools = @import("settings_tools.zig");
        \\const play_tools = @import("play_tools.zig");
        \\
        \\const Name = enum { set_theme, get_theme, select, play };
        \\
        \\pub fn callTool(name: Name) !void {
        \\    switch (name) {
        \\        .set_theme => try settings_tools.setTheme(),
        \\        .get_theme => try settings_tools.getTheme(),
        \\        .select => {},
        \\        .play => try play_tools.setPlayState(undefined),
        \\    }
        \\}
        \\
    },
    .{
        "src/mcp/settings_tools.zig",
        \\pub fn setTheme() !void {}
        \\pub fn getTheme() !void {}
        \\
    },
    .{
        "src/cli/args.zig",
        \\pub const UsageLine = struct { syntax: []const u8, tool: ?[]const u8 = null, text: ?[]const u8 = null };
        \\pub const usage_lines = [_]UsageLine{
        \\    .{ .syntax = "zigame theme <dir> ls [--json]", .text = "The project's UI theme." },
        \\    .{ .syntax = "zigame theme <dir> set <preset>", .text = "Restyle the UI." },
        \\    .{ .syntax = "zigame check <dir>", .tool = "check" },
        \\    .{ .syntax = "zigame undo <dir>" },
        \\    .{ .syntax = "zigame new <dir> [--name X]" },
        \\};
        \\
    },
    .{
        "src/cli/commands.zig",
        \\const settings_commands = @import("settings_commands.zig");
        \\const history_commands = @import("history_commands.zig");
        \\
        \\const Command = enum { theme, check, undo, new };
        \\
        \\pub fn execute(command: Command) !void {
        \\    switch (command) {
        \\        .theme => return settings_commands.runTheme(undefined),
        \\        .check => {},
        \\        .undo => return history_commands.runUndo(undefined),
        \\        .new => return history_commands.runNew(undefined),
        \\    }
        \\}
        \\
    },
    .{
        "src/cli/settings_commands.zig",
        \\const api = @import("../ops/api.zig");
        \\
        \\pub fn runTheme(ops: api.Ops) !void {
        \\    try ops.setTheme(.{});
        \\    try ops.getTheme();
        \\}
        \\
    },
    .{
        "src/editor/slash_commands.zig",
        \\pub const rows = [_]Row{
        \\    .{ .name = "theme", .tool = "set_theme", .usage = "/theme <clean|pixel|rounded>" },
        \\};
        \\pub const excluded = [_]struct { tool: []const u8, reason: []const u8 }{
        \\    .{ .tool = "select", .reason = "a click in the scene tree is the person's door" },
        \\};
        \\const Row = struct { name: []const u8, tool: []const u8, usage: []const u8 };
        \\pub const builtin_doors = [_]struct { tool: []const u8, command: []const u8 }{
        \\    .{ .tool = "play", .command = "play" },
        \\    .{ .tool = "undo", .command = "undo" },
        \\};
        \\
    },
    .{
        "src/editor/hidden_tests.zig",
        \\test "nobody imports me" {}
        \\
    },
    .{
        "src/gpu/named_only.zig",
        \\test "gpu: only through a named test" {}
        \\
    },
    .{
        "src/net/wire.zig",
        \\//! The wire format (docs/NETWORKING.md → "The wire").
        \\/// One message on the wire.
        \\pub const Packet = struct { bytes: []const u8 };
        \\const checksum = @import("checksum.zig");
        \\const probe = @import("probe.zig");
        \\
        \\pub fn sum(packet: Packet) u32 {
        \\    return checksum.of(packet.bytes);
        \\}
        \\
        \\test {
        \\    _ = @import("wire_tests.zig");
        \\}
        \\
        \\test "wire: the probe answers" {
        \\    _ = probe;
        \\}
        \\
    },
    .{
        "src/net/wire_tests.zig",
        \\const wire = @import("wire.zig");
        \\
        \\test "wire: a packet round-trips" {
        \\    _ = wire.Packet;
        \\}
        \\
    },
    .{
        "tools/t/t_tests.zig",
        \\test "tool: one" {}
        \\
    },
    .{
        "docs/COMMANDS.md",
        \\# Commands
        \\
        \\| Command | What it does |
        \\| --- | --- |
        \\| `zigame theme <dir> ls [--json]` | The project's UI theme. |
        \\| `zigame theme <dir> set <preset>` | Restyle the UI (`set_theme`). |
        \\| `zigame check <dir>` | Check the project. |
        \\| `zigame undo <dir>` | Undo the last agent turn (the person's alone). |
        \\
    },
    .{
        "docs/NETWORKING.md",
        \\# Networking
        \\
        \\## The wire
        \\
        \\A `Packet` crosses the wire (src/net/wire.zig).
        \\
        \\## Lockstep
        \\
        \\Every peer sends a `Packet` per tick.
        \\
    },
    .{
        "src/ops/api/tool_table.zig",
        \\pub const forbidden_tool_names = [_][]const u8{
        \\    "undo",
        \\    "redo",
        \\};
        \\
    },
    .{
        "src/ops/api/tools_session.zig",
        \\pub const rows = [_]Tool{
        \\    .{ .name = "play", .description = "Start running the scene. Scripts run.", .mutates = true },
        \\};
        \\const Tool = struct { name: []const u8, description: []const u8, mutates: bool = false };
        \\
    },
    .{
        "src/mcp/play_tools.zig",
        \\const api = @import("../ops/api.zig");
        \\
        \\pub fn setPlayState(ops: api.Ops) !void {
        \\    try ops.setPlayState();
        \\}
        \\
    },
    .{
        "src/cli/history_commands.zig",
        \\pub fn runUndo(dir: []const u8) !void {
        \\    _ = dir;
        \\}
        \\
        \\pub fn runNew(dir: []const u8) !void {
        \\    _ = dir;
        \\}
        \\
    },
    .{
        "src/net/checksum.zig",
        \\pub fn of(bytes: []const u8) u32 {
        \\    return @intCast(bytes.len);
        \\}
        \\
        \\test {}
        \\
    },
    .{
        "src/net/probe.zig",
        \\test {}
        \\
    },
    .{
        "src/cli/twice.zig",
        \\const api = @import("../ops/api.zig");
        \\
        \\pub fn applyTwice(ops: api.Ops) !void {
        \\    try ops.getTheme(); try ops.getTheme();
        \\    try ops.getTheme();
        \\}
        \\
    },
    // A field three types share (`trusted`), for `refs Project.trusted`:
    // reached through a parameter, a field chain, `Self`, a local built by a
    // call, a capture and a struct literal; another type's field, an enum
    // literal, an `anytype` parameter, and a file that cannot see the type.
    .{
        "src/project/project.zig",
        \\pub const OpenOptions = struct { trusted: bool = true };
        \\
        \\/// An open project.
        \\pub const Project = struct {
        \\    trusted: bool = true,
        \\    name: []const u8 = "",
        \\
        \\    const Self = @This();
        \\
        \\    pub fn open(options: OpenOptions) Project {
        \\        return .{ .trusted = options.trusted };
        \\    }
        \\
        \\    pub fn canRun(self: *const Self) bool {
        \\        return self.trusted;
        \\    }
        \\};
        \\
        \\pub const Outcome = struct { trusted: bool, asked: bool };
        \\
    },
    .{
        "src/project/host.zig",
        \\const project = @import("project.zig");
        \\const Project = project.Project;
        \\
        \\pub const Host = struct {
        \\    project: *Project,
        \\    outcome: project.Outcome,
        \\};
        \\
        \\const Mode = enum { trusted, untrusted };
        \\
        \\pub fn run(host: *Host, maybe: ?*Project) bool {
        \\    if (!host.project.trusted) return false;
        \\    const p = project.Project.open(.{ .trusted = false });
        \\    var copy = p;
        \\    copy.trusted = host.outcome.trusted;
        \\    if (maybe) |m| _ = m.trusted;
        \\    const mode: Mode = .trusted;
        \\    _ = mode == Mode.trusted;
        \\    return copy.trusted;
        \\}
        \\
        \\pub fn check(thing: anytype) bool {
        \\    return thing.trusted;
        \\}
        \\
        \\pub fn ask(thing: anytype) bool {
        \\    return thing.trusted();
        \\}
        \\
    },
    .{
        "src/project/project_tests.zig",
        \\const project = @import("project.zig");
        \\
        \\test "a project opens trusted" {
        \\    var p = project.Project.open(.{});
        \\    p.trusted = false;
        \\}
        \\
    },
    .{
        "src/net/verdict.zig",
        \\pub fn ok(v: anytype) bool {
        \\    return v.trusted;
        \\}
        \\
    },
};

const Fixture = struct {
    tmp: std.testing.TmpDir,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        for (fixture) |file| try write(tmp.dir, file[0], file[1]);
        return .{ .tmp = tmp };
    }

    fn deinit(f: *Fixture) void {
        f.tmp.cleanup();
    }

    /// The answer to `args`, owned by the caller.
    fn ask(f: *Fixture, args: []const []const u8) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        _ = try cli.run(gpa, io, .{ .root = f.tmp.dir }, args, &out.writer);
        return out.toOwnedSlice();
    }
};

fn write(dir: std.Io.Dir, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(io, parent);
    try dir.writeFile(io, .{ .sub_path = path, .data = data });
}

fn expectHas(answer: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, answer, needle) == null) {
        std.debug.print("\n--- expected to find:\n{s}\n--- in:\n{s}\n---\n", .{ needle, answer });
        return error.TestExpectedEqual;
    }
}

fn expectLacks(answer: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, answer, needle) != null) {
        std.debug.print("\n--- expected NOT to find:\n{s}\n--- in:\n{s}\n---\n", .{ needle, answer });
        return error.TestExpectedEqual;
    }
}

test "graph def: a method re-declared on Session follows its alias to the fn" {
    var f = try Fixture.init();
    defer f.deinit();
    const answer = try f.ask(&.{ "def", "Session.advance" });
    defer gpa.free(answer);
    try expectHas(answer, "src/ops/ops.zig:11  pub const advance = tick_ops.advance\n");
    try expectHas(answer, "Advance the world by real time.");
    try expectHas(answer, "= src/ops/tick_ops.zig:4  pub fn advance(self: *Session, real_seconds: f64) u32");
    // The bare name finds the fn itself, ranked with the alias.
    const bare = try f.ask(&.{ "def", "advance" });
    defer gpa.free(bare);
    try expectHas(bare, "src/ops/tick_ops.zig:4  pub fn advance(self: *Session, real_seconds: f64) u32");
    try expectHas(bare, "Step the simulation; returns the frames run.");
    try expectHas(bare, "src/ops/ops.zig:11");
}

test "graph def: a type, a field, a test name and a miss with the nearest names" {
    var f = try Fixture.init();
    defer f.deinit();
    const session = try f.ask(&.{ "def", "Session" });
    defer gpa.free(session);
    try expectHas(session, "src/ops/ops.zig:7  pub const Session = struct");
    const field = try f.ask(&.{ "def", "Ops.vtable" });
    defer gpa.free(field);
    try expectHas(field, "src/ops/api.zig:6  vtable: *const VTable");
    const by_test = try f.ask(&.{ "def", "a packet round-trips" });
    defer gpa.free(by_test);
    try expectHas(by_test, "src/net/wire_tests.zig:3  test \"wire: a packet round-trips\"");
    const miss = try f.ask(&.{ "def", "advanse" });
    defer gpa.free(miss);
    try expectHas(miss, "def advanse: nothing declared with that name");
    try expectHas(miss, "advance");
}

test "graph refs: counted by file with the enclosing fn, tests apart" {
    var f = try Fixture.init();
    defer f.deinit();
    const answer = try f.ask(&.{ "refs", "setTheme" });
    defer gpa.free(answer);
    // Each hit: file:line, the enclosing fn, the line's code.
    try expectHas(answer, "  src/cli/settings_commands.zig:4 runTheme: try ops.setTheme(.{});\n");
    try expectHas(answer, "  src/ops/ops.zig:20 vtable: .setTheme = settings_ops.opSetTheme,\n");
    try expectHas(answer, "tests:");
    try expectHas(answer, "  src/ops/ops_tests.zig:5 test \"theme: through the ops door\": try session.ops().setTheme(.{ .preset = \"pixel\" });\n");
    // It says the list is all of them, and what a search by name cannot see.
    try expectHas(answer, "complete: every mention of setTheme in the 33 .zig files is above");
    try expectHas(answer, "cannot include: a name made at comptime");
    const code = try f.ask(&.{ "refs", "setTheme", "--no-tests" });
    defer gpa.free(code);
    try expectLacks(code, "ops_tests.zig");
    try expectHas(code, "runTheme");
    try expectHas(code, "complete: every mention of setTheme outside tests in the 33 .zig files is above (2 more in tests)");
    const only_tests = try f.ask(&.{ "refs", "setTheme", "--tests" });
    defer gpa.free(only_tests);
    try expectLacks(only_tests, "runTheme");
    // A string that names it is a mention too (a tool's name in a table).
    const tool = try f.ask(&.{ "refs", "set_theme" });
    defer gpa.free(tool);
    try expectHas(tool, "src/ops/api/tools_game.zig:2 rows: .{ .name = \"set_theme\", .description =");
    const miss = try f.ask(&.{ "refs", "nothingCallsThis" });
    defer gpa.free(miss);
    try expectHas(miss, "refs nothingCallsThis: no mentions");
}

test "graph cap: every door of a capability, from any door's name" {
    var f = try Fixture.init();
    defer f.deinit();
    for ([_][]const []const u8{ &.{ "cap", "set_theme" }, &.{ "cap", "/theme" }, &.{ "cap", "setTheme" } }) |args| {
        const answer = try f.ask(args);
        defer gpa.free(answer);
        try expectHas(answer, "cap set_theme");
        try expectHas(answer, "op    src/ops/settings_ops.zig:4  opSetTheme");
        try expectHas(answer, "src/ops/api.zig:13  Ops.setTheme");
        try expectHas(answer, "mcp   src/ops/api/tools_game.zig:2  set_theme (mutates)");
        try expectHas(answer, "src/mcp/settings_tools.zig:1  setTheme");
        try expectHas(answer, "cli   zigame theme <dir> set <preset>");
        try expectHas(answer, "src/cli/settings_commands.zig:3  runTheme");
        try expectHas(answer, "/     /theme  src/editor/slash_commands.zig:2");
        try expectHas(answer, "docs  docs/COMMANDS.md:6  | `zigame theme <dir> set <preset>` | Restyle the UI (`set_theme`). |");
        try expectHas(answer, "tests src/ops/ops_tests.zig (1), src/ops/settings_ops_tests.zig (1)");
        try expectHas(answer, "missing: none");
    }
    // `zigame theme` is the door of two ops: both are shown.
    const cli_door = try f.ask(&.{ "cap", "zigame", "theme" });
    defer gpa.free(cli_door);
    try expectHas(cli_door, "cap set_theme");
    try expectHas(cli_door, "cap get_theme");
    // A door left out is named, and an excluded `/` row gives its reason.
    const get = try f.ask(&.{ "cap", "get_theme" });
    defer gpa.free(get);
    try expectHas(get, "missing: / row");
    const select = try f.ask(&.{ "cap", "select" });
    defer gpa.free(select);
    try expectHas(select, "/     excluded: a click in the scene tree is the person's door");
    try expectHas(select, "missing: op, cli");
    const miss = try f.ask(&.{ "cap", "set_them" });
    defer gpa.free(miss);
    try expectHas(miss, "cap set_them: no tool, command or / row by that name. Nearest: set_theme");
}

test "graph cap: a tool row whose description is joined or computed, and a door naming a tool no row has, answer without a crash" {
    // Round fixes11: `cap` crashed on a `/` row naming a tool whose
    // description was `"…" ++ "…"`, which the table did not read as a tool.
    var f = try Fixture.init();
    defer f.deinit();
    try write(f.tmp.dir, "src/ops/api/tools_game.zig",
        \\pub const rows = [_]Tool{
        \\    .{ .name = "set_theme", .description = "Restyle the whole UI from one sheet. Widgets follow it at once.", .mutates = true },
        \\    .{ .name = "get_theme", .description = "The project's theme." },
        \\    .{ .name = "select", .description = "Select entities in the scene." },
        \\    .{ .name = "list_fonts", .description = "Every font a theme " ++ "can name. " ++
        \\        "And its look." },
        \\    .{ .name = "list_ghosts", .description = std.fmt.comptimePrint("{d} ghosts.", .{3}) },
        \\};
        \\const Tool = struct { name: []const u8, description: []const u8, mutates: bool = false };
        \\
    );
    try write(f.tmp.dir, "src/editor/slash_commands.zig",
        \\pub const rows = [_]Row{
        \\    .{ .name = "theme", .tool = "set_theme", .usage = "/theme <clean|pixel|rounded>" },
        \\    .{ .name = "fonts", .tool = "list_fonts", .usage = "/fonts" },
        \\    .{ .name = "ghosts", .tool = "list_ghosts", .usage = "/ghosts" },
        \\    .{ .name = "phantom", .tool = "phantom_tool", .usage = "/phantom" },
        \\};
        \\const Row = struct { name: []const u8, tool: []const u8, usage: []const u8 };
        \\
    );
    const fonts = try f.ask(&.{ "cap", "/fonts" });
    defer gpa.free(fonts);
    try expectHas(fonts, "cap list_fonts: Every font a theme can name.");
    try expectHas(fonts, "/     /fonts  src/editor/slash_commands.zig:3");
    const by_name = try f.ask(&.{ "cap", "list_fonts" });
    defer gpa.free(by_name);
    try expectHas(by_name, "mcp   src/ops/api/tools_game.zig:5  list_fonts");
    const ghosts = try f.ask(&.{ "cap", "/ghosts" });
    defer gpa.free(ghosts);
    try expectHas(ghosts, "cap list_ghosts: (a description built at compile time)");
    const phantom = try f.ask(&.{ "cap", "/phantom" });
    defer gpa.free(phantom);
    try expectHas(phantom, "cap phantom_tool: a door names this tool, but no row in src/ops/api/tools_*.zig does: skipped");
    const phantom_json = try f.ask(&.{ "cap", "/phantom", "--json" });
    defer gpa.free(phantom_json);
    try expectHas(phantom_json, "\"skipped\"");
}

test "graph tests: a file's test files, tier, filter word and its count" {
    var f = try Fixture.init();
    defer f.deinit();
    const answer = try f.ask(&.{ "tests", "src/ops/tick_ops.zig" });
    defer gpa.free(answer);
    try expectHas(answer, "src/ops/tick_ops_tests.zig  2 tests  core `test`");
    try expectHas(answer, "-Dtest-filter=tick_ops_tests matches 2 tests in the tree");
    try expectHas(answer, "src/ops/tick_ops.zig  1 test  core `test`");
    // A tail is enough to name the file.
    const by_tail = try f.ask(&.{ "tests", "tick_ops.zig" });
    defer gpa.free(by_tail);
    try expectHas(by_tail, "src/ops/tick_ops_tests.zig  2 tests");
}

test "graph tests: how a test file is reached, and when no root reaches it" {
    var f = try Fixture.init();
    defer f.deinit();
    const via_block = try f.ask(&.{ "tests", "settings_ops_tests.zig" });
    defer gpa.free(via_block);
    try expectHas(via_block, "reached only through src/ops/ops.zig's `test {}` block (line 27)");
    try expectHas(via_block, "a filtered run compiles it");
    const named = try f.ask(&.{ "tests", "src/gpu/named_only.zig" });
    defer gpa.free(named);
    try expectHas(named, "test:all");
    try expectHas(named, "only through src/engine.zig's named test \"gpu: the named way in\"");
    const hidden = try f.ask(&.{ "tests", "src/editor/hidden_tests.zig" });
    defer gpa.free(hidden);
    try expectHas(hidden, "no test root reaches it");
    const tool = try f.ask(&.{ "tests", "tools/t/t_tests.zig" });
    defer gpa.free(tool);
    try expectHas(tool, "test:tools");
    // By name: the tests that mention it.
    const by_name = try f.ask(&.{ "tests", "setTheme" });
    defer gpa.free(by_name);
    try expectHas(by_name, "src/ops/ops_tests.zig: \"theme: through the ops door\"");
    try expectHas(by_name, "src/ops/settings_ops_tests.zig: \"set_theme writes the preset\"");
}

test "graph imports and importers: the edges and the layer" {
    var f = try Fixture.init();
    defer f.deinit();
    const imports = try f.ask(&.{ "imports", "src/ops/tick_ops.zig" });
    defer gpa.free(imports);
    try expectHas(imports, "1  src/ops/ops.zig  const Session = @import(\"ops.zig\").Session;\n");
    try expectHas(imports, "13  src/ops/tick_ops_tests.zig  [test {}]  _ = @import(\"tick_ops_tests.zig\");\n");
    try expectHas(imports, "layer: core (src/core.zig → src/ops/ops.zig → src/ops/tick_ops.zig)");
    const importers = try f.ask(&.{ "importers", "src/ops/ops.zig" });
    defer gpa.free(importers);
    try expectHas(importers, "src/core.zig:3  ops.session  pub const session = @import(\"ops/ops.zig\");\n");
    try expectHas(importers, "src/ops/tick_ops.zig:1  Session  const Session = @import(\"ops.zig\").Session;\n");
    try expectHas(importers, "complete: every @import of src/ops/ops.zig in the 33 .zig files is above");
    const engine_only = try f.ask(&.{ "imports", "src/mcp/tools.zig" });
    defer gpa.free(engine_only);
    try expectHas(engine_only, "layer: engine only (the core tier cannot reach it)");
}

test "graph doc: the doc of a folder, and where the docs mention a word" {
    var f = try Fixture.init();
    defer f.deinit();
    const by_path = try f.ask(&.{ "doc", "src/net/wire.zig" });
    defer gpa.free(by_path);
    try expectHas(by_path, "docs/NETWORKING.md → \"The wire\"");
    try expectHas(by_path, "src/CLAUDE.md:8");
    const word = try f.ask(&.{ "doc", "Packet" });
    defer gpa.free(word);
    try expectHas(word, "  docs/NETWORKING.md:5 \"The wire\": A `Packet` crosses the wire (src/net/wire.zig).\n");
    try expectHas(word, "  docs/NETWORKING.md:9 \"Lockstep\": Every peer sends a `Packet` per tick.\n");
    // Where the code declares the word, so the binding needs no second query.
    try expectHas(word, "in code: src/net/wire.zig:3  pub const Packet = struct");
    const miss = try f.ask(&.{ "doc", "Teleporter" });
    defer gpa.free(miss);
    try expectHas(miss, "doc Teleporter: no doc mentions it");
}

test "graph index: a cached index sees an edit on the next query" {
    var f = try Fixture.init();
    defer f.deinit();
    var cache = try f.tmp.dir.createDirPathOpen(io, ".zig-cache/graph", .{});
    defer cache.close(io);
    {
        var index = try index_mod.open(gpa, io, .{ .root = f.tmp.dir, .cache = cache }, .{});
        defer index.deinit();
        try std.testing.expect(index.stats.parsed > 20);
    }
    {
        var index = try index_mod.open(gpa, io, .{ .root = f.tmp.dir, .cache = cache }, .{});
        defer index.deinit();
        try std.testing.expectEqual(@as(u32, 0), index.stats.parsed);
    }
    try write(f.tmp.dir, "src/net/wire.zig",
        \\pub const Packet = struct { bytes: []const u8 };
        \\pub fn freshlyAdded() void {}
        \\
    );
    var index = try index_mod.open(gpa, io, .{ .root = f.tmp.dir, .cache = cache }, .{});
    defer index.deinit();
    try std.testing.expectEqual(@as(u32, 1), index.stats.parsed);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    _ = try cli.run(gpa, io, .{ .root = f.tmp.dir, .cache = cache }, &.{ "def", "freshlyAdded" }, &out.writer);
    try expectHas(out.written(), "src/net/wire.zig:2  pub fn freshlyAdded() void");
}

test "graph: answers stay short unless asked" {
    var f = try Fixture.init();
    defer f.deinit();
    const answer = try f.ask(&.{ "refs", "Session", "--limit", "1" });
    defer gpa.free(answer);
    try expectHas(answer, "1 above, 5 held back (--all)");
    const json = try f.ask(&.{ "def", "advance", "--json" });
    defer gpa.free(json);
    try expectHas(json, "\"path\":\"src/ops/tick_ops.zig\"");
    try expectHas(json, "\"line\":4");
    const usage = try f.ask(&.{"bogus"});
    defer gpa.free(usage);
    try expectHas(usage, "unknown query `bogus`");
    try expectLacks(usage, "usage:");
}

test "graph cap: a person-only capability, a built-in `/` door, a command with no tool, an op behind a handler" {
    var f = try Fixture.init();
    defer f.deinit();
    // `forbidden_tool_names`: no MCP tool by design, so not a missing door;
    // `zigame undo` spells the name; `/undo` is a built-in door.
    const undo = try f.ask(&.{ "cap", "/undo" });
    defer gpa.free(undo);
    try expectHas(undo, "cap undo: the person's alone: never an MCP tool");
    try expectHas(undo, "mcp   none by design: src/ops/api/tool_table.zig:2  forbidden_tool_names");
    try expectHas(undo, "cli   zigame undo <dir>");
    try expectHas(undo, "/     /undo  src/editor/slash_commands.zig:");
    try expectHas(undo, "docs  docs/COMMANDS.md:8  | `zigame undo <dir>` |");
    try expectLacks(undo, "mcp\n");
    // The whole query quoted as one word answers the same.
    const quoted = try f.ask(&.{"cap /undo"});
    defer gpa.free(quoted);
    try expectHas(quoted, "cap undo: the person's alone");
    // A command no tool is behind.
    const new = try f.ask(&.{ "cap", "zigame", "new" });
    defer gpa.free(new);
    try expectHas(new, "cap zigame new: a CLI command with no MCP tool");
    try expectHas(new, "cli   zigame new <dir> [--name X]");
    try expectHas(new, "handler src/cli/history_commands.zig:5  runNew");
    try expectHas(new, "missing: mcp");
    // `play`'s op has another name: the one its MCP handler calls.
    const play = try f.ask(&.{ "cap", "play" });
    defer gpa.free(play);
    try expectHas(play, "cap play: Start running the scene.");
    try expectHas(play, "Ops.setPlayState");
    try expectHas(play, "handler src/mcp/play_tools.zig:3  setPlayState");
    try expectHas(play, "/     /play");
}

test "graph refs: a line once, the enclosing fn after its run" {
    var f = try Fixture.init();
    defer f.deinit();
    const answer = try f.ask(&.{ "refs", "getTheme", "--no-tests" });
    defer gpa.free(answer);
    try expectHas(answer, "refs getTheme: 7 mentions");
    try expectHas(answer, "  src/cli/twice.zig:4 applyTwice: try ops.getTheme(); try ops.getTheme();\n  src/cli/twice.zig:5 applyTwice: try ops.getTheme();\n");
}

test "graph refs Type.field: the field's accesses through any variable, another type's left out" {
    var f = try Fixture.init();
    defer f.deinit();
    const answer = try f.ask(&.{ "refs", "Project.trusted" });
    defer gpa.free(answer);
    try expectHas(answer, "refs Project.trusted: the field src/project/project.zig:5  trusted: bool = true\n");
    // Sure: the receiver's type is Project, through a parameter and a field
    // chain, `Self`, a local a call returned, a capture, and a literal the fn returns.
    try expectHas(answer, "code, Project's (the receiver's type is Project):\n");
    try expectHas(answer, "  src/project/host.zig:12 run: if (!host.project.trusted) return false;\n");
    try expectHas(answer, "  src/project/host.zig:15 run: copy.trusted = host.outcome.trusted;\n");
    try expectHas(answer, "  src/project/host.zig:16 run: if (maybe) |m| _ = m.trusted;\n");
    try expectHas(answer, "  src/project/host.zig:19 run: return copy.trusted;\n");
    try expectHas(answer, "  src/project/project.zig:11 Project.open: return .{ .trusted = options.trusted };\n");
    try expectHas(answer, "  src/project/project.zig:15 Project.canRun: return self.trusted;\n");
    // Not sure: an `anytype` parameter.
    try expectHas(answer, "code, maybe (the parser cannot tell the receiver's type):\n  src/project/host.zig:23 check: return thing.trusted;\n");
    try expectHas(answer, "tests, Project's (the receiver's type is Project):\n  src/project/project_tests.zig:5 test \"a project opens trusted\": p.trusted = false;\n");
    // Another type's field of that name, and an enum literal, are counted and left out.
    try expectLacks(answer, "host.zig:13");
    try expectLacks(answer, "host.zig:17");
    // A declaration reached through a type, and a call: never a bool field.
    try expectLacks(answer, "host.zig:18");
    try expectLacks(answer, "host.zig:27");
    try expectHas(answer, "left out, another type's: OpenOptions.trusted 2, Outcome.trusted 1; enum literals `.trusted` 1; fns and declarations named `trusted` 2\n");
    // A file that cannot see Project is not searched; the answer says so.
    try expectLacks(answer, "verdict.zig");
    try expectHas(answer, "complete: every `.trusted` in the 3 .zig files that can see src/project/project.zig (of 33) is counted above\n");
    try expectHas(answer, "cannot include: `@field(x, \"trusted\")` and other strings");
    const code = try f.ask(&.{ "refs", "Project.trusted", "--no-tests" });
    defer gpa.free(code);
    try expectLacks(code, "project_tests.zig");
    try expectHas(code, "src/project/host.zig:12 run:");
}

test "graph tests: a file's own `_tests.zig` by name, and the tests that call a file's fns" {
    var f = try Fixture.init();
    defer f.deinit();
    // settings_ops_tests.zig imports ops.zig, not settings_ops.zig: its name says whose it is.
    const sibling = try f.ask(&.{ "tests", "src/ops/settings_ops.zig" });
    defer gpa.free(sibling);
    try expectHas(sibling, "src/ops/settings_ops_tests.zig  1 test  core `test`");
    // No test file of its own: the test files that call its pub fns.
    const callers = try f.ask(&.{ "tests", "src/mcp/settings_tools.zig" });
    defer gpa.free(callers);
    try expectHas(callers, "no test file imports it; 2 test files call its pub fns");
    try expectHas(callers, "src/ops/ops_tests.zig  1 call: setTheme  core `test`");
}

test "graph doc: a folder's docs are found by its path, not its bare name" {
    var f = try Fixture.init();
    defer f.deinit();
    const answer = try f.ask(&.{ "doc", "src/net" });
    defer gpa.free(answer);
    try expectHas(answer, "docs naming src/net/:");
    try expectHas(answer, "docs/NETWORKING.md:5 \"The wire\": A `Packet` crosses the wire (src/net/wire.zig).");
    // `net` alone is in "Networking": not a mention of the folder.
    try expectLacks(answer, "1 Networking");
}

test "graph index: another query's half-written cache file does not stop this one saving" {
    var f = try Fixture.init();
    defer f.deinit();
    var cache = try f.tmp.dir.createDirPathOpen(io, ".zig-cache/graph", .{});
    defer cache.close(io);
    // What a writer that shared one temp name would trip over.
    var in_the_way = try cache.createDirPathOpen(io, index_mod.cache_name ++ ".tmp", .{});
    in_the_way.close(io);
    {
        var index = try index_mod.open(gpa, io, .{ .root = f.tmp.dir, .cache = cache }, .{});
        defer index.deinit();
    }
    var index = try index_mod.open(gpa, io, .{ .root = f.tmp.dir, .cache = cache }, .{});
    defer index.deinit();
    try std.testing.expectEqual(@as(u32, 0), index.stats.parsed);
}

test "graph tests: a filtered run's \"passed\" also counts the unnamed blocks it runs" {
    var f = try Fixture.init();
    defer f.deinit();
    const answer = try f.ask(&.{ "tests", "src/ops/tick_ops_tests.zig" });
    defer gpa.free(answer);
    // core.zig, ops.zig, tick_ops.zig and wire.zig's blocks run for sure; checksum.zig's
    // when the compiler reaches `wire.sum`; probe.zig is named only in a named test.
    try expectHas(answer, "-Dtest-filter=tick_ops_tests matches 2 tests in the tree; the run says 6–7 passed (4–5 unnamed `test {}` blocks always run)");
}

test "graph tests: a word in a test's name finds the test and the filter that runs it" {
    var f = try Fixture.init();
    defer f.deinit();
    const word = try f.ask(&.{ "tests", "round-trips" });
    defer gpa.free(word);
    try expectHas(word, "-Dtest-filter=round-trips matches 1 test in src/");
    try expectHas(word, "src/net/wire_tests.zig: \"wire: a packet round-trips\"  [core `test`]");
    const phrase = try f.ask(&.{ "tests", "a packet" });
    defer gpa.free(phrase);
    try expectHas(phrase, "-Dtest-filter=\"a packet\" matches 1 test in src/");
}
