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
    // Whatever is in a picture is a part of making it.
    if (system == .render) return workOf(system);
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

/// What is known of a hitch beside what was measured in it.
pub const Around = struct {
    /// It is a run's, which plays it again and has every frame to be opened.
    in_run: bool = false,
    /// No other frame that is kept had the same behind it.
    alone: bool = false,

    /// Whether the computer may have been behind it. While a person plays there
    /// is no second time, and what waits for a worker or for the graphics card
    /// looks as if it took long itself.
    pub fn unsure(self: Around, hitch: *const Hitch) bool {
        return self.alone and !self.in_run and hitch.what().len == 0 and ours(hitch);
    }
};

/// Whether the same took the time in both.
pub fn sameBehind(left: *const Hitch, right: *const Hitch) bool {
    if (left.on_gpu != right.on_gpu) return false;
    if (left.on_gpu) return std.mem.eql(u8, left.pass.slice(), right.pass.slice());
    return left.system == right.system and left.part == right.part and
        std.mem.eql(u8, left.script_path.slice(), right.script_path.slice());
}

/// What happened in a hitch, the likeliest cause first: "scenes/level2.json
/// was loaded and 14 shaders were made". When nothing did, who took the time.
pub fn cause(arena: Allocator, hitch: *const Hitch) Text {
    const others = "other programs had the processor for {f} ms of it";
    if (hitch.again_ms) |ms| return print(arena, "the same frame took {f} ms when it was played again", .{words.ms(ms)});
    if (hitch.held_up and hitch.on_gpu) return print(arena, "the graphics card took that long over a picture that usually takes {f} ms", .{words.ms(hitch.usual_picture_ms orelse hitch.usual_ms)});
    if (hitch.held_up) return print(arena, others, .{words.ms(hitch.others_ms)});
    const why = try ownCause(arena, hitch);
    return if (words.othersMatter(hitch.others_ms, hitch.ms)) print(arena, "{s}, and " ++ others, .{ why, words.ms(hitch.others_ms) }) else why;
}

/// What was behind it in a few words, for a row with its time beside it: the
/// likeliest cause alone, or who took the time.
pub fn causeShort(arena: Allocator, hitch: *const Hitch) Text {
    if (hitch.again_ms != null) return "the computer, not the game";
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

/// No frame a person saw it stop at, or none that the game was behind. A game
/// that is slow in every frame is told so: it has none that stands out.
pub fn smooth(arena: Allocator, hitches: *const report.Hitches, seen: *const report.Seen, budget_ms: f64) Text {
    const slow = hitches.usual_ms > budget_ms;
    const kept = try span(arena, hitches);
    const lead: []const u8 = if (slow) try print(arena, "Slow in every frame: {f} ms is usual, and {d} pictures a second leave {f} ms.", .{ words.ms(hitches.usual_ms), words.rateOf(budget_ms), words.ms(budget_ms) }) else "Smooth";
    if (seen.held_up != 0) return print(arena, "{s}{s} what else this computer does{s} held it up {s} in {s}, for {s}{f} ms.", .{
        lead,
        if (slow) " And" else ", but for",
        if (slow) "" else ": that",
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
    if (slow) return print(arena, "{s} {s} in {s} stood out by much.", .{ lead, if (first) "But for the first after Play, none" else "None", kept });
    return print(arena, "{s}{s} in {s} took {s}.", .{
        lead,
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
    const usual = if (hasUsual(hitch)) try print(arena, " where {f} is usual", .{words.ms(hitch.usual_ms)}) else "";
    return print(arena, "Frame {d}{s} took {f} ms{s}: {s}{s}.", .{ hitch.frame, when, words.ms(hitch.ms), usual, hitch.cause, doubt(hitch) });
}

/// The first frame of all has none before it.
fn hasUsual(hitch: *const report.Hitch) bool {
    return !hitch.at_start or hitch.usual_ms != 0;
}

fn doubt(hitch: *const report.Hitch) []const u8 {
    return if (hitch.unsure and !words.othersMatter(hitch.others_ms, hitch.ms)) ", or the computer was busy" else "";
}

/// One frame opened (`opened_frame.zig`): what it took, against the usual.
pub fn openedVerdict(arena: Allocator, opened: *const report.Opened) Text {
    const gpu_ms = opened.gpu_ms orelse 0;
    const cost = @max(opened.cpu_ms, gpu_ms);
    const when = if (opened.seconds_ago) |seconds| try print(arena, ", {s},", .{try ago(arena, seconds)}) else "";
    const side = if (gpu_ms > opened.cpu_ms) "GPU" else "CPU";
    const usual = if (opened.hitch != null and !hasUsual(&opened.hitch.?))
        ""
    else if (cost > opened.usual_ms * 1.25)
        try print(arena, ", where {f} is usual", .{words.ms(opened.usual_ms)})
    else
        ", about as long as most";
    return print(arena, "Frame {d}{s} took {f} ms on the {s}{s}.", .{ opened.number, when, words.ms(cost), side, usual });
}

/// What was in it when nothing stood out: its dearest system.
pub fn openedWhat(arena: Allocator, system: *const report.System, ran: std.EnumSet(parts.Kind)) Text {
    return print(arena, "The most of it went to {s}: {f} ms.", .{ try workOfAll(arena, system.system, ran), words.ms(system.ms) });
}

/// What happened in the opened frame `number`, or in the slowest of those it
/// is one of: what is known is of that one.
pub fn openedCause(arena: Allocator, number: u64, hitch: *const report.Hitch) Text {
    const lead = if (number == hitch.frame) "What happened" else try print(arena, "It goes with frame {d}, which took {f} ms", .{ hitch.frame, words.ms(hitch.ms) });
    return print(arena, "{s}: {s}{s}.", .{ lead, hitch.cause, doubt(hitch) });
}

pub const ask_for_all = "Ask for a report of the game (`get_perf` or `zigame perf`): it says who is behind each part.";

/// What to do about it: the likeliest cause's.
pub fn hitchNext(arena: Allocator, hitch: *const Hitch, around: Around) Text {
    const what = hitch.what();
    if (what.len == 0 or hitch.held_up) {
        if (!ours(hitch)) return "Nothing in the game: the computer was busy with something else.";
        const unsure = around.unsure(hitch);
        if (hitch.system == .scripts and !hitch.on_gpu and hitch.script_path.len != 0) {
            const first = if (unsure) "Ask for a run (`zigame perf`, `get_perf` with `frames`). If it is slow there too, s" else "S";
            return print(arena, "{s}pread what {s} did in that frame over several, or do it before it is needed.", .{ first, hitch.script_path.slice() });
        }
        if (unsure) return "Ask for a run (`zigame perf`, `get_perf` with `frames`): it plays such a frame again, and only the game's own is slow there too.";
        if (hitch.part == .loading and !hitch.on_gpu) return words.loading_ahead;
        if (around.in_run) return print(arena, "Open that frame: the same run with `frame` {d} says what each system took of it.", .{hitch.number});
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
