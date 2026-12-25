//! `zigame effect <dir> ls|show|make|strip|check|bake|sprites`
//! (docs/EFFECTS.md): what effects a project has, a new one from a sentence,
//! pictures of one from its start to its end, what is wrong with a file, and
//! simulated smoke or fire as a sheet. Each is one op; the pictures are drawn
//! without a window.
const std = @import("std");
const args_mod = @import("args.zig");
const api = @import("../ops/api.zig");
const commands = @import("commands.zig");
const command_session = @import("command_session.zig");
const effect_tools = @import("../mcp/effect_tools.zig");
const headless = @import("../gpu/headless.zig");
const sprites = @import("../effects/sprites.zig");

const Invocation = args_mod.Invocation;
const Writer = std.Io.Writer;
const exit_ok = commands.exit_ok;
const exit_failure = commands.exit_failure;

/// Largest effect file `make --file` reads.
const max_file_bytes = 1 << 20;

pub fn run(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const action = invocation.effect_action.?;
    if (action == .sprites) return listSprites(invocation, out);
    const arena = init.arena.allocator();
    const session = (try command_session.openSession(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const draws = switch (action) {
        .strip, .bake => true,
        .make => !invocation.effect.no_strip,
        else => false,
    };
    var renderer: ?headless.SessionRenderer = if (draws) headless.SessionRenderer.init(init.gpa, session.project.root) catch null else null;
    defer if (renderer) |*live| {
        session.setRenderer(null);
        live.deinit();
    };
    if (renderer) |*live| session.setRenderer(live.renderer());
    const ops = session.ops();
    const words = invocation.rest();
    const first: []const u8 = if (words.len > 0) words[0] else "";
    const own = &invocation.effect;
    switch (action) {
        .sprites => unreachable,
        .ls, .show => {
            const report = ops.effects(arena, .{ .name = first }) catch |err| return command_session.describeOpsError(err, out);
            if (report.refused.len > 0) return refused(out, report.refused);
            if (invocation.json) return json(out, .{ .effects = report.rows, .text = report.text });
            for (report.rows) |*row| try writeRow(out, row);
            if (report.text.len > 0) try out.print("\n{s}", .{report.text});
        },
        .check => {
            const report = ops.effects(arena, .{ .name = first, .check = true }) catch |err| return command_session.describeOpsError(err, out);
            if (report.refused.len > 0) return refused(out, report.refused);
            return checked(out, &report, invocation.json);
        },
        .make => {
            const text = if (invocation.file) |path| std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, .limited(max_file_bytes)) catch |err| {
                try out.print("{s} could not be read ({s})\n", .{ path, @errorName(err) });
                return exit_failure;
            } else "";
            const made = ops.makeEffect(arena, .{
                .name = invocation.name orelse "",
                .words = first,
                .like = own.like orelse "",
                .settings = try own.settings(arena),
                .json = text,
                .replace = own.replace,
                .strip = !own.no_strip,
            }) catch |err| return command_session.describeOpsError(err, out);
            if (made.refused.len > 0) return refused(out, made.refused);
            if (invocation.json) return json(out, .{ .name = made.name, .path = made.path, .like = made.like, .changes = made.changes, .unused = made.unused, .replaced = made.replaced, .instead_of_ready = made.instead_of_ready, .strip = made.strip, .notes = made.notes });
            try effect_tools.madeText(out, &made);
        },
        .strip => {
            const strip = ops.effectStrip(arena, .{
                .name = first,
                .settings = try own.settings(arena),
                .frames = invocation.frames orelse 8,
                .seconds = @floatCast(invocation.seconds orelse 0),
                .width = invocation.width orelse 400,
                .height = invocation.height orelse 300,
                .light = own.light orelse "auto",
                .motion = own.motion orelse "auto",
                .lift = own.lift,
                .seed = std.math.lossyCast(u32, invocation.seed orelse 1),
                .simple = own.simple,
                .out = invocation.out orelse "",
            }) catch |err| return command_session.describeOpsError(err, out);
            if (strip.refused.len > 0) return refused(out, strip.refused);
            if (invocation.json) return json(out, .{ .path = strip.path, .width = strip.width, .height = strip.height, .frames = strip.frames, .notes = strip.notes });
            try effect_tools.stripText(out, &strip);
        },
        .bake => {
            const baked = ops.bakeEffect(arena, .{
                .name = first,
                .fluid = own.fluid orelse "",
                .columns = own.columns orelse 8,
                .rows = own.rows orelse 8,
                .side = own.side orelse 128,
                .from = own.start orelse 0,
                .seconds = @floatCast(invocation.seconds orelse 0),
                .out = invocation.out orelse "",
            }) catch |err| return command_session.describeOpsError(err, out);
            if (baked.refused.len > 0) return refused(out, baked.refused);
            if (invocation.json) return json(out, .{ .path = baked.path, .bytes = baked.bytes, .emitter = baked.emitter, .notes = baked.notes });
            try effect_tools.bakedText(out, &baked);
        },
    }
    return exit_ok;
}

/// What is wrong with the files, in the lines `zigame check` prints.
pub fn checked(out: *Writer, report: *const api.EffectsReport, as_json: bool) !u8 {
    var errors: usize = 0;
    for (report.findings) |*finding| errors += @intFromBool(finding.severity == .err);
    const ok = errors == 0;
    if (as_json) {
        _ = try json(out, .{ .ok = ok, .effects = report.rows.len, .findings = report.findings });
        return if (ok) exit_ok else exit_failure;
    }
    for (report.findings) |finding| try command_session.printDiagnostic(out, finding);
    if (report.findings.len == 0) {
        try out.print("{d} effect(s), nothing wrong\n", .{report.rows.len});
    } else try out.print("{s}: {d} errors, {d} warnings\n", .{ if (ok) "ok" else "failed", errors, report.findings.len - errors });
    return if (ok) exit_ok else exit_failure;
}

fn refused(out: *Writer, why: []const u8) !u8 {
    try out.print("{s}\n", .{why});
    return exit_failure;
}

fn json(out: *Writer, value: anytype) !u8 {
    var text: std.json.Stringify = .{ .writer = out };
    try text.write(value);
    try out.writeByte('\n');
    return exit_ok;
}

pub fn writeRow(out: *Writer, row: *const api.EffectRow) Writer.Error!void {
    if (row.problem.len > 0) return out.print("  {s:<14} cannot be played: {s}\n", .{ row.name, row.problem });
    try out.print("  {s:<14} {s} {d} s, {d} particles; {s}{s}\n    {s}\n", .{ row.name, if (row.loops) "goes on, one turn is" else "is seen for", row.seconds, row.particles, if (row.settings.len > 0) row.settings else "size, speed", if (row.file.len > 0) " (own file)" else "", row.about });
}

/// The pictures an effect can use without a file.
fn listSprites(invocation: Invocation, out: *Writer) !u8 {
    if (invocation.json) return json(out, .{ .sprites = &sprites.all });
    for (&sprites.all) |*one| {
        try out.print("  {s:<8} {s}{s}\n", .{ one.name, one.about, switch (one.use) {
            .particle => "",
            .strip => " (beams, ribbons)",
            .mark => " (decals)",
        } });
    }
    return exit_ok;
}

test {
    _ = @import("effect_commands_tests.zig");
}
