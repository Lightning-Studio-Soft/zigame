//! **A command on an older project is that version's to run**
//! (docs/PROJECT_FORMAT.md → "The engine version"). `projectOf` says which
//! commands that is true of, and `handOver` starts the project's version with
//! the same command line, or says why it can't and what to type instead. A
//! command that version doesn't have (`new_commands.zig`) is not passed on.
//!
//! Everything said here goes to stderr: a command's stdout is its answer, and
//! a script or an agent reads it as one.
const std = @import("std");
const args_mod = @import("args.zig");
const new_commands = @import("new_commands.zig");
const engine_store = @import("../package/engine_store.zig");
const engine_start = @import("../package/engine_store_start.zig");
const engine_versions_ops = @import("../ops/engine_versions_ops.zig");
const shell_word = @import("../util/shell_word.zig");
const version = @import("../version.zig");

const Invocation = args_mod.Invocation;
const Writer = std.Io.Writer;
const Store = engine_store.Store;
const megabytes = engine_versions_ops.megabytes;

/// The project folder `invocation` works on, when that project's version
/// decides which zigame runs it; null for a command that is this zigame's own.
/// No `else`: a new command has to choose.
pub fn projectOf(invocation: Invocation) ?[]const u8 {
    return switch (invocation.command) {
        // `commands.runEditor` hands over itself: the editor asks the person
        // when the version is not here, and an update goes in first.
        .editor,
        // About zigame, this computer or a folder that is no project yet.
        .help,
        .version,
        .new,
        .docs,
        .features,
        .agent_setup,
        .doctor,
        .update,
        .update_check,
        .runtimes,
        .engine,
        // Plays the project on its own version and on this one.
        .upgrade,
        // An older version has no behaviour but its own.
        .behaviour,
        // Whether this one opens what players of an older one saved.
        .saves,
        // Git's, whatever the project runs on. An older version can't begin
        // one, and without one no upgrade is taken.
        .start_history,
        .trust,
        .signing,
        .turbo,
        // Talks to the zigame that is running, or was started by it.
        .drive,
        .worker,
        => null,
        // These work on the current folder when they name none.
        .history, .version_history, .fork, .aside, .packages, .add => invocation.dir orelse ".",
        .run,
        .build,
        .check,
        .screenshot,
        .capture,
        .play_look,
        .sound,
        .scene,
        .mcp,
        .schema,
        .how_to,
        .checkpoint,
        .undo,
        .redo,
        .@"test",
        .events,
        .bench,
        .snapshot,
        .replay,
        .trail,
        .rollback,
        .scenes,
        .asset,
        .prefab,
        .vars,
        .input,
        .player,
        .rumble,
        .fighter,
        .vat,
        .body,
        .animation,
        .limbs,
        .check_creature,
        .nav,
        .ragdolls,
        .sfx,
        .music,
        .texture,
        .timeline,
        .effect,
        .remove_file,
        .screen,
        .planet,
        .copies,
        .theme,
        .window,
        .physics,
        .audio,
        .rendering,
        .perf,
        .network,
        .crowd,
        .cloth,
        .progress,
        .metadata,
        .snap,
        .environment,
        .weather,
        .style,
        .camera,
        .tags,
        .strings,
        .subtitles,
        .colorblind,
        .ui,
        .publish_workflow,
        .agent_files,
        .agent_model,
        .native,
        .eval,
        .lua,
        .lanes,
        .publish,
        .permissions,
        .net,
        .tool,
        .blender,
        .tripo,
        => invocation.dir,
    };
}

/// The person asked for the zigame they started, whatever the project names.
pub fn asksForThisEngine(invocation: Invocation, environ: *const std.process.Environ.Map) bool {
    if (invocation.this_engine) return true;
    const value = environ.get(engine_start.this_engine_env) orelse return false;
    return std.mem.eql(u8, value, "1");
}

pub const HandOver = struct {
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    store: *const Store,
    /// This process's whole command line, program name first.
    argv: []const []const u8,
    environ: *const std.process.Environ.Map,
    this_engine: bool = false,
    hide_console: bool = false,
    released: bool = engine_start.released,
    ours: []const u8 = version.engine,
    how: ?engine_start.Start.How = null,
    /// Told when an engine is about to start: nothing after it is certain to
    /// run (`.replace`).
    before: ?Before = null,

    pub const Before = struct { ctx: *anyopaque, call: *const fn (ctx: *anyopaque) void };
};

/// **Run the command in the project's version.** The exit code to end with, or
/// null when the project opens here. With `.replace` a command handed over
/// never returns. `typed` is the command line without the program's name.
pub fn handOver(hand: HandOver, dir: []const u8, typed: []const []const u8, say: *Writer) !?u8 {
    const decision = try engine_start.decide(hand.arena, hand.store, .{
        .dir = dir,
        .this_engine = hand.this_engine,
        .started = engine_start.startedByZigame(hand.environ),
        .released = hand.released,
        .ours = hand.ours,
    });
    // Before it is started, or fetched for this command.
    if (try sayNew(hand, dir, decision, typed, say)) return 1;
    switch (decision) {
        .here => |here| {
            var buffer: [256]u8 = undefined;
            if (engine_start.note(here, hand.ours, &buffer)) |text| try say.print("zigame: {s}\n", .{text});
            return null;
        },
        .start => |engine| return try startIt(hand, engine, say),
        .missing => |missing| {
            try say.print("zigame: this project runs on zigame {s}, which is not on this computer\n", .{missing.release.version});
            if (try engine_start.standInNote(hand.arena, missing.named, missing.release.version)) |text| try say.print("  {s}\n", .{text});
            try say.print("  get it ({d} MB):  zigame engine fetch {f}\n", .{ megabytes(missing.bytes()), shell_word.of(missing.release.version) });
            try sayThisTime(hand, say);
            if (missing.patch) |patch| try say.print("  zigame {s} fixes {s}: to use it, set \"engine\" to \"{s}\" in project.json\n", .{ patch.version, missing.release.version, patch.version });
            return 1;
        },
        .damaged => |damaged| {
            try say.print("zigame: this project runs on zigame {s}, and the copy on this computer is not the one that was released, so it was not started\n  {s}\n", .{ damaged.release.version, damaged.path });
            if (try engine_start.standInNote(hand.arena, damaged.named, damaged.release.version)) |text| try say.print("  {s}\n", .{text});
            if (damaged.release.entry) |entry| try say.print("  get it again ({d} MB):  zigame engine fetch {f}\n", .{ megabytes(entry.size), shell_word.of(damaged.release.version) });
            try sayThisTime(hand, say);
            return 1;
        },
    }
}

/// Whether `typed` asks for what the project's version doesn't have. Then it is
/// said, with the two ways to use it.
fn sayNew(hand: HandOver, dir: []const u8, decision: engine_start.Decision, typed: []const []const u8, say: *Writer) !bool {
    const runs_on = switch (decision) {
        .here => return false,
        .start => |engine| engine.version,
        .missing => |missing| missing.release.version,
        .damaged => |damaged| damaged.release.version,
    };
    const new = new_commands.lackedBy(&new_commands.table, runs_on, typed) orelse return false;
    const named = try engine_store.engineNamed(hand.arena, hand.store.io, dir) orelse runs_on;
    try say.print("zigame: `{f}` came with zigame {s}, and this project runs on {s}\n", .{ new, new.since, runs_on });
    if (try engine_start.standInNote(hand.arena, named, runs_on)) |text| try say.print("  {s}\n", .{text});
    try say.print("  move the project to this zigame:  zigame upgrade {f}\n", .{shell_word.of(dir)});
    try say.print("  use this zigame this time:        add {s}\n", .{engine_start.this_engine_flag});
    return true;
}

/// Start `engine` with this command line, and end as it ends.
pub fn startIt(hand: HandOver, engine: engine_store.Engine, say: *Writer) !u8 {
    var start: engine_start.Start = .{
        .allocator = hand.allocator,
        .io = hand.store.io,
        .program = engine.path,
        .argv = hand.argv,
        .environ = hand.environ,
        .hide_console = hand.hide_console,
    };
    if (hand.how) |how| start.how = how;
    if (hand.before) |before| before.call(before.ctx);
    return engine_start.startEngine(start) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotStarted => {
            try say.print("zigame: zigame {s} is on this computer and did not start\n  {s}\n", .{ engine.version, engine.path });
            try sayThisTime(hand, say);
            return 1;
        },
    };
}

fn sayThisTime(hand: HandOver, say: *Writer) !void {
    try say.print("  open it in zigame {s} this time:  add {s}\n", .{ hand.ours, engine_start.this_engine_flag });
}

test {
    _ = @import("engine_handover_tests.zig");
}
