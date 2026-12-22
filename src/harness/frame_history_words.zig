//! The sentences about the last ten minutes (`frame_history.zig`): which frame
//! made the game stutter, what happened in it, and what to do about it. In the
//! words of the frame report (`frame_report_words.zig`), which tells them.
const std = @import("std");
const perf = @import("perf.zig");
const parts = @import("parts.zig");
const frame_history = @import("frame_history.zig");
const report = @import("frame_report.zig");
const words = @import("frame_report_words.zig");

const Allocator = std.mem.Allocator;
const Text = error{OutOfMemory}![]const u8;
const Hitch = frame_history.Hitch;
const Happened = frame_history.Happened;
const print = std.fmt.allocPrint;

/// A thing that happened, as the end of a sentence.
fn happenedText(arena: Allocator, happened: *const Happened) Text {
    const name = happened.name.slice();
    const short = try happenedShort(arena, happened);
    return switch (happened.kind) {
        .asset => if (happened.count > 1 and name.len != 0) print(arena, "{s}, {s} the last", .{ short, name }) else short,
        .spawn => print(arena, "{s}, {s} the first", .{ short, named(name) }),
        .garbage => print(arena, "{s} its scripts had thrown away", .{short}),
        else => short,
    };
}

/// The same in a few words.
fn happenedShort(arena: Allocator, happened: *const Happened) Text {
    const name = happened.name.slice();
    const many = happened.count > 1;
    return switch (happened.kind) {
        .play => "Play began",
        .scene => if (name.len == 0) "a scene was loaded" else print(arena, "{s} was loaded", .{name}),
        .shader => if (many) print(arena, "{d} shaders were made", .{happened.count}) else "a shader was made",
        .asset => if (many or name.len == 0) print(arena, "{d} assets were read", .{happened.count}) else print(arena, "{s} was read", .{name}),
        .spawn => print(arena, "{f} entities were made", .{words.count(happened.count)}),
        .garbage => print(arena, "Lua cleared {f}", .{words.megabytes(happened.count)}),
        .destroy => print(arena, "{f} entities were destroyed", .{words.count(happened.count)}),
        .script_error => if (name.len == 0) "a script failed" else print(arena, "the script on {s} failed", .{name}),
    };
}

fn named(name: []const u8) []const u8 {
    return if (name.len == 0) "one without a name" else name;
}

/// What the picture is made with, or the system's own name.
fn workOf(system: perf.System) []const u8 {
    return switch (system) {
        .render => "making the picture",
        .scripts => "the scripts",
        .ui => "the game's screens",
        .audio => "sound",
        .behaviours => "the built-in behaviours",
        .crowd => "the crowds",
        .particles => "the particles",
        .animation => "the animations",
        .physics => "physics",
    };
}

/// A system with all that ran in its time: nobody knows how much of it was
/// whose.
fn workOfAll(arena: Allocator, system: perf.System, ran: std.EnumSet(parts.Kind)) Text {
    var with: std.ArrayList([]const u8) = .empty;
    try with.append(arena, workOf(system));
    var kinds = ran.iterator();
    while (kinds.next()) |kind| if (kind.system() == system) try with.append(arena, words.partTitle(kind));
    var out: std.ArrayList(u8) = .empty;
    for (with.items, 0..) |name, index| {
        const between = if (index == 0) "" else if (index + 1 == with.items.len) " and " else ", ";
        try out.print(arena, "{s}{s}", .{ between, name });
    }
    return out.items;
}

/// What happened in a hitch, the likeliest cause first: "scenes/level2.json
/// was loaded and 14 shaders were made". When nothing did, who took the time.
pub fn cause(arena: Allocator, hitch: *const Hitch) Text {
    const others = "other programs had the processor for {f} ms of it";
    if (hitch.held_up and hitch.on_gpu) return print(arena, "the graphics card took that long over a picture that usually takes {f} ms", .{words.ms(hitch.usual_picture_ms orelse hitch.usual_ms)});
    if (hitch.held_up) return print(arena, others, .{words.ms(hitch.others_ms)});
    const why = try ownCause(arena, hitch);
    return if (words.othersMatter(hitch.others_ms, hitch.ms)) print(arena, "{s}, and " ++ others, .{ why, words.ms(hitch.others_ms) }) else why;
}

/// What was behind it in a few words, for a row with its time beside it: the
/// likeliest cause alone, or who took the time.
pub fn causeShort(arena: Allocator, hitch: *const Hitch) Text {
    if (hitch.held_up) return if (hitch.on_gpu) "the graphics card, not the game" else "other programs";
    if (hitch.what().len != 0) return happenedShort(arena, &hitch.what()[0]);
    if (hitch.on_gpu) return if (hitch.pass.len == 0) "the graphics card" else print(arena, "drawing {s}", .{try words.passName(arena, hitch.pass.slice())});
    if (hitch.system == .scripts and hitch.script_path.len != 0) return print(arena, "{s} on {s}", .{ hitch.script_path.slice(), named(hitch.script_name.slice()) });
    if (!ours(hitch)) return "nothing in the game";
    if (hitch.part) |part| return words.partName(arena, part, hitch.part_name.slice());
    return workOfAll(arena, hitch.system, hitch.parts);
}

/// The game's own part in it.
fn ownCause(arena: Allocator, hitch: *const Hitch) Text {
    const what = hitch.what();
    if (what.len == 0) return whoTook(arena, hitch);
    var out: std.Io.Writer.Allocating = .init(arena);
    for (what, 0..) |*happened, index| {
        const between = if (index == 0) "" else if (index + 1 == what.len) " and " else ", ";
        out.writer.print("{s}{s}", .{ between, try happenedText(arena, happened) }) catch return error.OutOfMemory;
    }
    return out.written();
}

fn whoTook(arena: Allocator, hitch: *const Hitch) Text {
    if (hitch.on_gpu) {
        if (hitch.pass.len == 0) return "the graphics card took that long over the picture";
        return print(arena, "the graphics card took {f} ms longer than usual to draw {s}", .{ words.ms(hitch.pass_grew_ms), try words.passName(arena, hitch.pass.slice()) });
    }
    if (hitch.system == .scripts and hitch.script_path.len != 0) return print(arena, "{s} on {s} took {f} ms of it", .{ hitch.script_path.slice(), named(hitch.script_name.slice()), words.ms(hitch.script_ms) });
    if (!ours(hitch)) return "nothing the game did explains it";
    if (hitch.part) |part| return print(arena, "{s} took {f} ms of it", .{ try words.partName(arena, part, hitch.part_name.slice()), words.ms(hitch.part_ms) });
    return print(arena, "{s} took {f} ms of it", .{ try workOfAll(arena, hitch.system, hitch.parts), words.ms(hitch.system_ms) });
}

/// Whether the game was behind it. When most of the time was outside every
/// system and nothing happened, the computer was busy with something else.
pub fn ours(hitch: *const Hitch) bool {
    return !hitch.held_up and (hitch.what().len != 0 or hitch.on_gpu or hitch.system_ms >= hitch.ms / 3);
}

/// "12 seconds ago", as a part of a sentence.
pub fn ago(arena: Allocator, seconds: f64) Text {
    if (seconds < 1.5) return "just now";
    if (seconds < 90) return print(arena, "{d:.0} seconds ago", .{seconds});
    return print(arena, "{d:.0} minutes ago", .{seconds / 60});
}

/// The same for a column of them: "12 s ago".
pub fn agoShort(arena: Allocator, seconds: f64) Text {
    if (seconds < 1.5) return "just now";
    if (seconds < 90) return print(arena, "{d:.0} s ago", .{seconds});
    return print(arena, "{d:.0} min ago", .{seconds / 60});
}

/// The time the kept frames are of. A run has frames, no hours.
fn span(arena: Allocator, hitches: *const report.Hitches) Text {
    if (hitches.of_run) |frames| return print(arena, "these {f} frames", .{words.count(frames)});
    if (hitches.seconds < 90) return print(arena, "the last {d:.0} seconds", .{@max(hitches.seconds, 2)});
    return print(arena, "the last {d:.0} minutes", .{hitches.seconds / 60});
}

/// "once", "3 times", or "at least 128 times" when there may have been more.
fn times(arena: Allocator, count: u64, hitches: *const report.Hitches) Text {
    if (count == 1) return if (hitches.more) "at least once" else "once";
    return print(arena, "{s}{d} times", .{ if (hitches.more) "at least " else "", count });
}

/// No frame a person saw it stop at, or none that the game was behind.
pub fn smooth(arena: Allocator, hitches: *const report.Hitches, seen: *const report.Seen) Text {
    const kept = try span(arena, hitches);
    if (seen.held_up != 0) return print(arena, "Smooth, but for what else this computer does: that held it up {s} in {s}, for {s}{f} ms.", .{
        try times(arena, seen.held_up, hitches),
        kept,
        if (seen.held_up == 1) "" else "up to ",
        words.ms(seen.held_up_ms),
    });
    // What the list under it has is not said to be nothing.
    var first = false;
    var others = false;
    for (hitches.list) |*hitch| if (hitch.at_start) {
        first = true;
    } else {
        others = true;
    };
    return print(arena, "Smooth{s} in {s} took {s}.", .{
        if (first) ", but for the first frame after Play: no other" else ": no frame",
        kept,
        if (others) "long enough to be seen" else "much longer than the rest",
    });
}

/// A game that is fast enough but for a few frames.
pub fn stutters(arena: Allocator, hitches: *const report.Hitches, count: u64, worst: *const report.Hitch) Text {
    if (count == 1 and !hitches.more) return print(arena, "It stuttered once in {s}: a frame took {f} ms, and {f} is usual.", .{ try span(arena, hitches), words.ms(worst.ms), words.ms(worst.usual_ms) });
    return print(arena, "It stutters: {s} in {s} a frame took much longer than the usual {f} ms, up to {f} ms.", .{ try times(arena, count, hitches), try span(arena, hitches), words.ms(worst.usual_ms), words.ms(worst.ms) });
}

pub fn hitchWhat(arena: Allocator, hitch: *const report.Hitch) Text {
    const when = if (hitch.seconds_ago) |seconds| try print(arena, ", {s},", .{try ago(arena, seconds)}) else "";
    return print(arena, "Frame {d}{s} took {f} ms where {f} is usual: {s}.", .{ hitch.frame, when, words.ms(hitch.ms), words.ms(hitch.usual_ms), hitch.cause });
}

/// One frame opened (`opened_frame.zig`): what it took, against the usual.
pub fn openedVerdict(arena: Allocator, opened: *const report.Opened) Text {
    const gpu_ms = opened.gpu_ms orelse 0;
    const cost = @max(opened.cpu_ms, gpu_ms);
    const when = if (opened.seconds_ago) |seconds| try print(arena, ", {s},", .{try ago(arena, seconds)}) else "";
    const side = if (gpu_ms > opened.cpu_ms) "GPU" else "CPU";
    const usual = if (cost > opened.usual_ms * 1.25) try print(arena, "where {f} is usual", .{words.ms(opened.usual_ms)}) else "about as long as most";
    return print(arena, "Frame {d}{s} took {f} ms on the {s}, {s}.", .{ opened.number, when, words.ms(cost), side, usual });
}

/// What was in it when nothing stood out: its dearest system.
pub fn openedWhat(arena: Allocator, system: *const report.System, ran: std.EnumSet(parts.Kind)) Text {
    return print(arena, "The most of it went to {s}: {f} ms.", .{ try workOfAll(arena, system.system, ran), words.ms(system.ms) });
}

/// An opened frame that something happened in.
pub fn openedCause(arena: Allocator, hitch: *const report.Hitch) Text {
    return print(arena, "What happened: {s}.", .{hitch.cause});
}

pub const ask_for_all = "Ask for a report of the game (`get_perf` or `zigame perf`): it says who is behind each part.";

/// What to do about it: the likeliest cause's. `in_run`: it is a run's, which
/// has every frame of it to be opened.
pub fn hitchNext(arena: Allocator, hitch: *const Hitch, in_run: bool) Text {
    const what = hitch.what();
    if (what.len == 0 or hitch.held_up) {
        if (!ours(hitch)) return "Nothing in the game: the computer was busy with something else.";
        if (hitch.system == .scripts and hitch.script_path.len != 0) return print(arena, "Spread what {s} did in that frame over several, or do it before it is needed.", .{hitch.script_path.slice()});
        if (in_run) return print(arena, "Open that frame: the same run with `frame` {d} says what each system took of it.", .{hitch.number});
        return "Ask for a run of it (`frames` or `replay`): it says what each system and each pass of the picture did.";
    }
    const name = what[0].name.slice();
    return switch (what[0].kind) {
        .play => "Nothing: the first frame makes what every later one has.",
        .scene => print(arena, "Open {s} behind a fade (a `SceneLoader` with `fade`), or load it `additive` before the player gets there.", .{if (name.len == 0) "it" else name}),
        .shader => "Have one of what appeared there in the picture from the start, behind the title: its shaders are made then.",
        .asset => print(arena, "Put {s} in the scene from the start, or make it smaller: it is read when it is first drawn.", .{if (name.len == 0) "it" else name}),
        .spawn => "Make them a few each frame, or make them at the start and move them in when they are needed.",
        .garbage => "Make fewer tables each frame: keep what `get` gave in a local, and use `set_position` instead of `set(\"Transform\", …)`.",
        .destroy => "Destroy them a few each frame, or put them out of sight and use them again.",
        .script_error => print(arena, "Fix the error of the script on {s}: every one of them is written down.", .{named(name)}),
    };
}

test {
    _ = @import("frame_history_words_tests.zig");
}
