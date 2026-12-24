//! **`zigame timeline <dir> …`**: the command-line door of the four time line ops
//! (docs/STORY.md → "From the command line and the agent"). Every answer is the op's
//! own words, which are what the agent reads too, and a refusal exits with 1.
//!
//! A change is one `edit:` checkpoint. Seconds are plain words, because `--at` is a
//! place in every other command.
const std = @import("std");
const args_mod = @import("args.zig");
const api = @import("../ops/api.zig");
const command_session = @import("command_session.zig");
const headless = @import("../gpu/headless.zig");
const shell_word = @import("../util/shell_word.zig");
const shot_words = @import("../story/shot_words.zig");

const Allocator = std.mem.Allocator;
const Invocation = args_mod.Invocation;
const Writer = std.Io.Writer;
const describeOpsError = command_session.describeOpsError;

const exit_ok: u8 = 0;
const exit_failure: u8 = 1;
const exit_usage: u8 = 2;

pub fn run(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const arena = init.arena.allocator();
    const session = (try command_session.openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const action = invocation.timeline_action.?;
    const rest = invocation.rest();
    var typed: ?[]const u8 = null;
    if (action == .shots and rest.len == 2 and std.mem.eql(u8, rest[1], "-")) {
        var buffer: [4096]u8 = undefined;
        var stdin = std.Io.File.stdin().readerStreaming(init.io, &buffer);
        typed = stdin.interface.allocRemaining(arena, .limited(shot_words.max_text + 1)) catch |err| {
            try out.print("zigame: could not read the shots from standard input ({s})\n", .{@errorName(err)});
            return exit_failure;
        };
    }
    // Only pictures need one.
    var renderer: ?headless.SessionRenderer = if (action != .strip) null else headless.SessionRenderer.init(init.gpa, session.project.root) catch |err| {
        try out.print("zigame: no GPU for the pictures ({s}); `zigame timeline {f} play {f}` says what happens in it\n", .{ @errorName(err), shell_word.of(invocation.dir.?), shell_word.of(rest[0]) });
        return exit_failure;
    };
    defer if (renderer) |*live| live.deinit();
    if (renderer) |*live| session.setRenderer(live.renderer());
    return answer(arena, session.ops(), &invocation, typed, out);
}

/// Ask the op and print what it says. `typed` is the text of the standard input, for
/// shots read from there.
pub fn answer(arena: Allocator, ops: api.Ops, invocation: *const Invocation, typed: ?[]const u8, out: *Writer) !u8 {
    const rest = invocation.rest();
    const said = switch (invocation.timeline_action.?) {
        .ls => ops.getTimeline(arena, .{}),
        .fields => ops.getTimeline(arena, .{ .fields = if (rest.len > 0) rest[0] else "file" }),
        .show => show: {
            var request: api.GetTimelineRequest = .{ .name = rest[0], .detail = invocation.detail };
            if (rest.len > 1) {
                // A number is a moment, a word a list.
                if (std.fmt.parseFloat(f64, rest[1])) |seconds| request.at = seconds else |_| request.list = rest[1];
            }
            if (invocation.from) |from| request.from = std.fmt.parseInt(u32, from, 10) catch {
                try out.print("zigame: --from is the number of a row, not \"{s}\"\n", .{from});
                return exit_usage;
            };
            break :show ops.getTimeline(arena, request);
        },
        .shots => ops.setTimeline(arena, .{
            .name = rest[0],
            .shots = typed orelse try std.mem.join(arena, "\n", rest[1..]),
            .checkpoint = true,
        }),
        .set, .add, .rm => edit: {
            const edits = (try editsOf(arena, invocation.timeline_action.?, rest[1..], out)) orelse return exit_usage;
            break :edit ops.setTimeline(arena, .{ .name = rest[0], .edits = edits, .checkpoint = true });
        },
        .strip, .play => strip: {
            const usual: api.TimelineStripRequest = .{ .name = rest[0] };
            const moments = try arena.alloc(f64, rest.len - 1);
            for (moments, rest[1..]) |*moment, word| moment.* = std.fmt.parseFloat(f64, word) catch {
                try out.print("zigame: \"{s}\" is not a moment in seconds\n", .{word});
                return exit_usage;
            };
            break :strip ops.timelineStrip(arena, .{
                .name = rest[0],
                .at = moments,
                .count = invocation.frames orelse 0,
                .width = invocation.width orelse usual.width,
                .height = invocation.height orelse usual.height,
                .out = invocation.out orelse "",
                // `--out` is the person's own path.
                .allow_outside_project = true,
                .pictures = invocation.timeline_action.? == .strip,
            });
        },
    } catch |err| return describeOpsError(err, out);
    defer said.deinit();
    if (invocation.json) {
        var json: std.json.Stringify = .{ .writer = out };
        try json.beginObject();
        inline for (.{ "refused", "path", "text", "picture", "width", "height" }) |field| {
            try json.objectField(field);
            try json.write(@field(said, field));
        }
        try json.endObject();
        try out.writeByte('\n');
    } else if (said.refused.len > 0) {
        try out.print("zigame: {s}\n", .{said.refused});
    } else {
        try out.print("{s}\n", .{said.text});
        if (said.picture.len > 0) try out.print("{s} ({d}x{d})\n", .{ said.picture, said.width, said.height });
    }
    return if (said.refused.len > 0) exit_failure else exit_ok;
}

/// The words after the name, as changes: a path and its value for `set`, a list and
/// its new rows for `add`, paths for `rm`. Null after saying what is missing.
fn editsOf(arena: Allocator, action: args_mod.TimelineAction, said: []const []const u8, out: *Writer) !?[]const api.TimelineEdit {
    var edits: std.ArrayList(api.TimelineEdit) = .empty;
    switch (action) {
        .set => {
            if (said.len % 2 != 0) {
                try out.print("zigame: set takes a path and a value for each change; \"{s}\" has none\n", .{said[said.len - 1]});
                return null;
            }
            var at: usize = 0;
            while (at < said.len) : (at += 2) try edits.append(arena, .{ .path = said[at], .typed = said[at + 1] });
        },
        .add => for (said[1..]) |row| try edits.append(arena, .{ .op = .add, .path = said[0], .typed = row }),
        .rm => for (said) |path| try edits.append(arena, .{ .op = .remove, .path = path }),
        else => unreachable,
    }
    return edits.items;
}

test {
    _ = @import("timeline_command_tests.zig");
}
