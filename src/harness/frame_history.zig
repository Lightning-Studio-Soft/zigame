//! **The last ten minutes** (docs/TESTING.md → "The last ten minutes"): what
//! every frame a person played took, in a ring of 32 bytes a frame, and of
//! the frames that stood out, what happened in them: a level loaded, a shader
//! made, a garbage collection. A stutter is over before anybody looks; this
//! is where it still is when they do.
//!
//! Times here are a wall clock's. Nothing of it reaches the event trace, a
//! digest or a replay.
const std = @import("std");
const perf = @import("perf.zig");
const events = @import("events.zig");
const gpu_timings = @import("gpu_timings.zig");
const parts = @import("parts.zig");
const steady = @import("steady.zig");
const WorkClock = @import("work_clock.zig").WorkClock;

const Allocator = std.mem.Allocator;

/// Ten minutes at sixty frames a second. A faster display has fewer.
pub const kept_frames = 10 * 60 * 60;

/// Frames in one column of a graph of all of it: two seconds.
pub const column_frames = 120;
pub const kept_columns = kept_frames / column_frames;

/// The file beside a recording: `bug.replay` has `bug.replay.perf.json`. It
/// names the machine it was played on, so no build carries it
/// (`carried_files.isSkipped`): an ending no game had for a file of its own.
pub const beside_extension = ".replay.perf.json";

/// Hitches kept, the newest. Ten minutes can have more (`moreHitches`).
pub const kept_hitches = 128;

/// Kinds of thing that happened in one hitch, the likeliest causes.
pub const max_happened = 5;

/// Slow frames this close together are one hitch.
const same_hitch_frames = 30;

/// Lua gives a little back every frame. This much at once is a collection.
const garbage_bytes = 512 * 1024;

/// Fewer entities than this at once are not why a frame was slow.
const many_entities = 20;

/// Milliseconds as a frame keeps them, in hundredths: 655.34 is the most it
/// can say. A hitch keeps its own time in full.
const Hundredths = u16;
const untimed = std.math.maxInt(Hundredths);

fn hundredths(ns: u64) Hundredths {
    return @intCast(@min((ns +| 5_000) / 10_000, untimed - 1));
}

fn msOf(value: Hundredths) f64 {
    return @as(f64, @floatFromInt(value)) / 100;
}

/// One frame.
pub const Frame = struct {
    /// The Session's number for it. It starts again at every Play and every
    /// level, so the history has its own count (`History.total`).
    number: u32 = 0,
    /// Milliseconds since the history began.
    at_ms: u32 = 0,
    cpu: Hundredths = 0,
    gpu: Hundredths = untimed,
    systems: [perf.system_count]Hundredths = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(Frame) <= 32);
    }

    /// What it did on the processor (`Sample.costNs`).
    pub fn cpuMs(self: *const Frame) f64 {
        return msOf(self.cpu);
    }

    /// The picture's time on the graphics card. Null: nobody timed it.
    pub fn gpuMs(self: *const Frame) ?f64 {
        return if (self.gpu == untimed) null else msOf(self.gpu);
    }

    /// Whether a picture was made in it: a long run draws one frame in so
    /// many, and the others are steps alone.
    pub fn drawn(self: *const Frame) bool {
        return self.gpu != untimed or self.systems[@backingInt(perf.System.render)] != 0;
    }

    /// The slower of the two, which is what the person waited for.
    pub fn ms(self: *const Frame) f64 {
        return msOf(self.slower());
    }

    fn slower(self: *const Frame) Hundredths {
        return if (self.gpu == untimed) self.cpu else @max(self.cpu, self.gpu);
    }

    pub fn systemMs(self: *const Frame, system: perf.System) f64 {
        return msOf(self.systems[@backingInt(system)]);
    }

    /// A hitch of this frame, by what is kept of it.
    fn alone(self: *const Frame, place: u64) Hitch {
        var hitch = Hitch{ .place = place, .number = self.number, .on_gpu = self.gpu != untimed and self.gpu > self.cpu };
        for (std.enums.values(perf.System)) |system| if (self.systemMs(system) > hitch.system_ms) {
            hitch.system = system;
            hitch.system_ms = self.systemMs(system);
        };
        return hitch;
    }
};

/// A name kept by value. What of a long one is left out is a `…`.
pub const Name = struct {
    pub const most = 128;
    const cut = "…";

    bytes: [most]u8 = @splat(0),
    len: u8 = 0,

    /// An entity's or a system's: it is told by how it begins.
    pub fn of(text: []const u8) Name {
        if (text.len <= most) return joined("", text, "");
        return joined("", wholeLetters(text[0 .. most - cut.len]), cut);
    }

    /// A file's: it is told by how its path ends. The folders that have the
    /// room, or as much of its own name.
    pub fn ofFile(path: []const u8) Name {
        if (path.len <= most) return joined("", path, "");
        const room = path[path.len - (most - cut.len) ..];
        if (std.mem.indexOfScalar(u8, room, '/')) |folder| return joined(cut, room[folder..], "");
        var kept = room;
        while (kept.len != 0 and isInsideLetter(kept[0])) kept = kept[1..];
        return joined(cut, kept, "");
    }

    /// One of the event log's, which keeps less of it and does not say so.
    fn ofRecord(record: *const events.Record) Name {
        const text = record.entityName();
        return if (text.len < events.max_name_len) joined("", text, "") else joined("", wholeLetters(text), cut);
    }

    fn joined(before: []const u8, text: []const u8, after: []const u8) Name {
        var name: Name = .{};
        for ([_][]const u8{ before, text, after }) |part| {
            @memcpy(name.bytes[name.len..][0..part.len], part);
            name.len += @intCast(part.len);
        }
        return name;
    }

    pub fn slice(self: *const Name) []const u8 {
        return self.bytes[0..self.len];
    }
};

fn isInsideLetter(byte: u8) bool {
    return byte & 0xC0 == 0x80;
}

/// `text` without the letter that its end cuts through.
fn wholeLetters(text: []const u8) []const u8 {
    var last = text.len;
    while (last != 0) {
        last -= 1;
        if (!isInsideLetter(text[last])) break;
    }
    if (last == text.len) return text;
    const length = std.unicode.utf8ByteSequenceLength(text[last]) catch return text;
    return if (last + length > text.len) text[0..last] else text;
}

/// Something that can hold a frame up, the likeliest first.
pub const Kind = enum {
    /// Play began: the first frame makes what every later one has.
    play,
    /// A scene or a level was loaded.
    scene,
    /// Pipelines were made: a material, an effect or a light seen for the
    /// first time.
    shader,
    /// Models, textures or sounds were read and decoded.
    asset,
    /// Many entities were made at once.
    spawn,
    /// Lua collected what its scripts had thrown away.
    garbage,
    destroy,
    /// A script failed, and its error was written down.
    script_error,
};

pub const Happened = struct {
    kind: Kind,
    /// How many; of `garbage`, the bytes it gave back.
    count: u64 = 1,
    name: Name = .{},
};

/// A frame, or a few right after each other, that took much longer than the
/// ones before.
pub const Hitch = struct {
    /// The slowest frame's place in the history (`History.at`), and the
    /// Session's number for it.
    place: u64 = 0,
    number: u64 = 0,
    ms: f64 = 0,
    /// The graphics card was the slower side of it. What a picture with as
    /// much in it usually takes there (null: nobody counts what is in one),
    /// and the pass that took the most longer than it usually does.
    on_gpu: bool = false,
    usual_picture_ms: ?f64 = null,
    pass: gpu_timings.Name = .{},
    pass_grew_ms: f64 = 0,
    /// What a frame like its slowest one took before it, and what each kind
    /// did (`Usuals`).
    usual_ms: f64 = 0,
    before: Usuals = .{},
    /// Slow frames in it, and the places of the first and the last.
    frames: u32 = 0,
    first_place: u64 = 0,
    last_place: u64 = 0,
    /// The slowest of its frames in which something was made or read that is
    /// made once: played again, such a frame is quick for that reason.
    made_place: ?u64 = null,
    made_ms: f64 = 0,
    /// What its slowest frame took when it was played again and was quick
    /// (`History.settle`).
    again_ms: ?f64 = null,
    /// The system that took the most of the slowest frame, and how much.
    system: perf.System = .render,
    system_ms: f64 = 0,
    /// What is timed for itself inside that system (`parts.zig`) and ran in
    /// the frame, and the one of them that took half of the system's time or
    /// more, with a native system's name: the caller fills them in.
    parts: std.EnumSet(parts.Kind) = .empty,
    part: ?parts.Kind = null,
    part_name: Name = .{},
    part_ms: f64 = 0,
    /// How long of it other programs had the processor. `held_up`: that is why
    /// it stood out, and what the game took of it would not have; or the
    /// graphics card took that long over the picture it always draws.
    others_ms: f64 = 0,
    held_up: bool = false,
    /// The script that took the most of it, with its file and its entity's
    /// name as the caller filled them in (`History.note`).
    script: ?u32 = null,
    script_ms: f64 = 0,
    script_path: Name = .{},
    script_name: Name = .{},
    happened: [max_happened]Happened = undefined,
    happened_len: u8 = 0,

    /// What happened in it, the likeliest cause first.
    pub fn what(self: *const Hitch) []const Happened {
        return self.happened[0..self.happened_len];
    }

    /// Whether it is the first frame after Play, which nobody plays through.
    pub fn atStart(self: *const Hitch) bool {
        return self.happened_len != 0 and self.happened[0].kind == .play;
    }

    /// `other`'s slowest frame is this one's too: all that is said of that one.
    fn takeSlowest(self: *Hitch, other: *const Hitch) void {
        var taken = other.*;
        inline for (.{ "before", "frames", "first_place", "last_place", "made_place", "made_ms", "happened", "happened_len" }) |field| {
            @field(taken, field) = @field(self, field);
        }
        self.* = taken;
    }

    /// The same kind twice is one, with both counts and the first one's name.
    fn add(self: *Hitch, seen: Happened) void {
        for (self.happened[0..self.happened_len]) |*held| if (held.kind == seen.kind) {
            held.count += seen.count;
            return;
        };
        var place: usize = self.happened_len;
        while (place > 0 and @backingInt(self.happened[place - 1].kind) > @backingInt(seen.kind)) place -= 1;
        if (place == max_happened) return;
        self.happened_len = @min(self.happened_len + 1, max_happened);
        std.mem.copyBackwards(Happened, self.happened[place + 1 .. self.happened_len], self.happened[place .. self.happened_len - 1]);
        self.happened[place] = seen;
    }
};

/// What a frame takes of late, and what the game takes of it, without the
/// time other programs had: one slow frame moves them little.
const Usual = struct {
    ns: f64 = 0,
    own_ns: f64 = 0,

    fn follow(self: *Usual, cost_ns: u64, own_ns: u64, budget_ms: f64) void {
        self.ns = followed(self.ns, cost_ns, budget_ms);
        self.own_ns = followed(self.own_ns, own_ns, budget_ms);
    }

    /// The usual, moved towards this frame by a twentieth at most: a frame ten
    /// times as long moves it as much as one a little longer.
    fn followed(usual_ns: f64, cost_ns: u64, budget_ms: f64) f64 {
        const cost: f64 = @floatFromInt(cost_ns);
        if (usual_ns == 0) return @min(cost, budget_ms * std.time.ns_per_ms);
        const most = @max(usual_ns / 20, 10_000);
        return usual_ns + std.math.clamp(cost - usual_ns, -most, most);
    }
};

/// A frame with a picture is held against those with one, and a step alone
/// against steps (`Frame.drawn`).
const Usuals = struct {
    drawn: Usual = .{},
    alone: Usual = .{},

    fn of(self: *Usuals, drawn: bool) *Usual {
        return if (drawn) &self.drawn else &self.alone;
    }

    /// What is expected of the next one. Until there was one of its kind that
    /// is what the other kind takes.
    fn expected(self: *const Usuals, drawn: bool) Usual {
        const own = if (drawn) self.drawn else self.alone;
        return if (own.ns != 0) own else if (drawn) self.alone else self.drawn;
    }

    fn expectedMs(self: *const Usuals, drawn: bool) f64 {
        return self.expected(drawn).ns / std.time.ns_per_ms;
    }
};

/// Two seconds of frames, as a graph draws them.
pub const Column = struct {
    worst: Hundredths = 0,
    /// The slowest frame's place.
    place: u64 = 0,
    hitch: bool = false,

    pub fn worstMs(self: *const Column) f64 {
        return msOf(self.worst);
    }
};

/// What the host has made so far, counted up: a frame's own is what it has
/// more than the one before.
pub const Made = struct {
    pipelines: u64 = 0,
    assets: u64 = 0,
    /// The last one, project-relative.
    asset: Name = .{},
};

/// One frame, handed over when it ends.
pub const Note = struct {
    sample: *const perf.Sample,
    /// The graphics card's side, where somebody times it.
    picture: gpu_timings.Newest = .{},
    /// Work after the frame's own time was taken, which holds up the next
    /// picture all the same: the level it asked for being loaded.
    after_ns: u64 = 0,
    at_ns: i96 = 0,
    made: *const Made = &.{},
    lua_bytes: u64 = 0,
    log: ?*const events.EventLog = null,
    budget_ms: f64 = perf.default_budget_ms,
};

pub const History = struct {
    frames: []Frame,
    columns: [kept_columns]Column = @splat(.{}),
    hitches: [kept_hitches]Hitch = undefined,
    /// Frames and hitches there ever were.
    total: u64 = 0,
    hitch_total: u64 = 0,
    usual: Usuals = .{},
    began_ns: i96 = 0,
    made: Made = .{},
    lua_bytes: u64 = 0,
    /// Events of the trace seen so far (`EventLog.total`).
    events_seen: u64 = 0,
    /// What was ever timed for itself inside a system: a frame keeps the
    /// systems alone.
    parts: std.EnumSet(parts.Kind) = .empty,
    /// The first frame of the recording that goes on, or that was the last.
    recorded_from: u64 = 0,
    /// A run's: a frame of it is whole once its picture is drawn, after its
    /// step. `open` is the one that waits for that, and only the Session's
    /// half reads the three (`ops/frame_history_ops.zig`).
    by_hand: bool = false,
    open: ?perf.Sample = null,
    open_after_ns: u64 = 0,
    /// What tells how long other programs had the processor, from the first
    /// frame on; what it said as the picture was begun, and what they took of
    /// a picture that is not part of a frame yet. The Session's half again.
    work: ?WorkClock = null,
    picture_began: ?u64 = null,
    picture_others_ns: u64 = 0,

    pub fn create(allocator: Allocator) error{OutOfMemory}!*History {
        const self = try allocator.create(History);
        errdefer allocator.destroy(self);
        self.* = .{ .frames = try allocator.alloc(Frame, kept_frames) };
        return self;
    }

    pub fn destroy(self: *History, allocator: Allocator) void {
        if (self.work) |*work| work.deinit();
        allocator.free(self.frames);
        allocator.destroy(self);
    }

    /// A frame ended. The hitch it is now the slowest frame of, or null: only
    /// the caller knows whose script that was.
    pub fn note(self: *History, seen: *const Note) ?*Hitch {
        const sample = seen.sample;
        // A window's own measure of a frame has the level's loading in it.
        const cpu_ns = sample.costNs() + if (sample.frame_ns == 0) seen.after_ns else 0;
        const gpu_ns = seen.picture.ns orelse 0;
        const cost_ns = @max(cpu_ns, gpu_ns);
        if (self.total == 0) {
            self.began_ns = seen.at_ns;
            // What was made before anybody played is no part of this frame.
            self.made = seen.made.*;
        }
        const place = self.total;
        const frame = &self.frames[@intCast(place % kept_frames)];
        frame.* = .{
            .number = @truncate(sample.frame),
            .at_ms = @intCast(std.math.clamp(@divTrunc(seen.at_ns - self.began_ns, std.time.ns_per_ms), 0, std.math.maxInt(u32))),
            .cpu = hundredths(cpu_ns),
            .gpu = if (seen.picture.ns) |ns| hundredths(ns) else untimed,
        };
        for (&frame.systems, sample.systems) |*kept, ns| kept.* = hundredths(ns);

        const column = &self.columns[@intCast(place / column_frames % kept_columns)];
        if (place % column_frames == 0) column.* = .{};
        if (frame.slower() >= column.worst) {
            column.worst = frame.slower();
            column.place = place;
        }
        const on_gpu = gpu_ns > cpu_ns;
        // The graphics card does not stand in line for the processor.
        const others_ns = if (on_gpu) 0 else @min(sample.others_ns, cpu_ns);
        // It took that long with nothing in the picture that says why: another
        // program had it, or it was saving power.
        const same_picture = on_gpu and if (seen.picture.expected_ns) |expected| steady.standsOut(@floatFromInt(gpu_ns), expected) else false;
        const own_ns = @max(cpu_ns - others_ns, if (same_picture) 0 else gpu_ns);
        const usual = self.usual.expected(frame.drawn());
        // A run's first picture after steps alone has none to be held against.
        const alike = !self.by_hand or usual.ns == 0 or self.usual.of(frame.drawn()).ns != 0;
        var hitch: ?*Hitch = null;
        if (alike and standsOut(cost_ns, usual.ns, seen.budget_ms)) {
            const held_up = (others_ns != 0 or same_picture) and !standsOut(own_ns, usual.own_ns, seen.budget_ms);
            // The graph marks what the game did.
            if (!held_up) column.hitch = true;
            hitch = self.noteHitch(&.{ .place = place, .cost_ns = cost_ns, .on_gpu = on_gpu and (held_up or !same_picture), .others_ns = others_ns, .held_up = held_up }, seen);
        }
        self.usual.of(frame.drawn()).follow(cost_ns, own_ns, seen.budget_ms);
        self.passOver(seen.made, seen.lua_bytes, seen.log);
        self.total += 1;
        return hitch;
    }

    /// What was made, given back and loaded so far is nothing of the next
    /// frame. By itself: a frame that is not kept.
    pub fn passOver(self: *History, made: *const Made, lua_bytes: u64, log: ?*const events.EventLog) void {
        self.made = made.*;
        self.lua_bytes = lua_bytes;
        if (log) |seen| self.events_seen = seen.total;
    }

    fn standsOut(cost_ns: u64, usual_ns: f64, budget_ms: f64) bool {
        const cost: f64 = @floatFromInt(cost_ns);
        return cost > budget_ms * std.time.ns_per_ms and steady.standsOut(cost, usual_ns);
    }

    /// A frame that stood out.
    const Slow = struct { place: u64, cost_ns: u64, on_gpu: bool, others_ns: u64, held_up: bool };

    fn noteHitch(self: *History, slow: *const Slow, seen: *const Note) ?*Hitch {
        const sample = seen.sample;
        const starts = if (seen.log) |log| playBegan(log, self.events_seen) else false;
        const hitch = (if (starts) null else self.goingOn(slow)) orelse self.begin(slow);
        hitch.frames += 1;
        hitch.last_place = slow.place;
        const ms = perf.nsToMs(slow.cost_ns);
        if (self.addWhatHappened(hitch, seen) and ms > hitch.made_ms) {
            hitch.made_place = slow.place;
            hitch.made_ms = ms;
        }
        if (ms <= hitch.ms) return null;
        hitch.ms = ms;
        hitch.usual_ms = hitch.before.expectedMs(self.frames[@intCast(slow.place % kept_frames)].drawn());
        hitch.on_gpu = slow.on_gpu;
        hitch.usual_picture_ms = if (seen.picture.expected_ns) |ns| ns / std.time.ns_per_ms else null;
        hitch.pass = seen.picture.grew;
        hitch.pass_grew_ms = seen.picture.grew_ns / std.time.ns_per_ms;
        hitch.place = slow.place;
        hitch.number = sample.frame;
        hitch.system = .render;
        for (std.enums.values(perf.System)) |system| {
            if (sample.systemNs(system) > sample.systemNs(hitch.system)) hitch.system = system;
        }
        hitch.system_ms = sample.systemMs(hitch.system);
        hitch.others_ms = perf.nsToMs(slow.others_ns);
        hitch.script = sample.script_entity;
        hitch.script_ms = perf.nsToMs(sample.script_ns);
        hitch.script_path = .{};
        hitch.script_name = .{};
        hitch.parts = .empty;
        hitch.part = null;
        return hitch;
    }

    /// The hitch a slow frame belongs to, when it follows close. One of the
    /// game's own is never part of one it was only held up in.
    fn goingOn(self: *History, slow: *const Slow) ?*Hitch {
        for (0..@intCast(@min(self.hitch_total, kept_hitches))) |back| {
            const hitch = &self.hitches[@intCast((self.hitch_total - 1 - back) % kept_hitches)];
            if (hitch.held_up == slow.held_up) return if (slow.place - hitch.last_place <= same_hitch_frames) hitch else null;
        }
        return null;
    }

    fn begin(self: *History, slow: *const Slow) *Hitch {
        const hitch = &self.hitches[@intCast(self.hitch_total % kept_hitches)];
        hitch.* = .{ .before = self.usual, .held_up = slow.held_up, .first_place = slow.place };
        self.hitch_total += 1;
        return hitch;
    }

    /// True when something was made or read in it that is made once.
    fn addWhatHappened(self: *const History, hitch: *Hitch, seen: *const Note) bool {
        const made = seen.made;
        const shaders = made.pipelines > self.made.pipelines;
        const assets = made.assets > self.made.assets;
        if (shaders) hitch.add(.{ .kind = .shader, .count = made.pipelines - self.made.pipelines });
        if (assets) hitch.add(.{ .kind = .asset, .count = made.assets - self.made.assets, .name = made.asset });
        if (self.lua_bytes > seen.lua_bytes +| garbage_bytes) hitch.add(.{ .kind = .garbage, .count = self.lua_bytes - seen.lua_bytes });
        const loaded = if (seen.log) |log| addEvents(hitch, log, self.events_seen) else false;
        return shaders or assets or loaded;
    }

    /// The first hitch that ends at `place` or after it and that playing it
    /// again tells more of: its slowest frame made nothing, and may have been
    /// held up. `only`: none but the one the frame of this number is in.
    pub fn nextDoubt(self: *History, place: u64, only: ?u64) ?*Hitch {
        const wanted = if (only) |number| self.hitchAt(self.placeOf(number) orelse return null) orelse return null else null;
        var next: ?*Hitch = null;
        for (self.hitches[0..@intCast(@min(self.hitch_total, kept_hitches))]) |*hitch| {
            if (hitch.held_up or hitch.made_place == hitch.place or hitch.last_place < place) continue;
            if (wanted != null and wanted.? != hitch) continue;
            if (next == null or hitch.first_place < next.?.first_place) next = hitch;
        }
        return next;
    }

    /// The next frame is held against what was usual before `hitch`.
    pub fn expectAsBefore(self: *History, hitch: *const Hitch) void {
        self.usual = hitch.before;
    }

    /// **The frames of `hitch`, played again** (`again`): a run is the same
    /// every time. One that is quick then did not take long for what the game
    /// does in it, but was held up. What stood out both times took what the
    /// quicker of the two did, and that one is kept: it can be played once more.
    pub fn settle(self: *History, hitch: *Hitch, again: *const History, budget_ms: f64) void {
        var slowest: ?u64 = null;
        var ms: f64 = 0;
        var place = hitch.first_place;
        while (place <= hitch.last_place) : (place += 1) {
            // Not kept, or not played again: what is told of it stays.
            const frame = self.at(place) orelse return;
            const once = frame.ms();
            const twice = (again.at(place) orelse return).ms();
            const took = if (hitch.made_place == place) once else @min(once, twice);
            if (took <= ms or !standsOut(@intFromFloat(took * std.time.ns_per_ms), hitch.before.expected(frame.drawn()).ns, budget_ms)) continue;
            slowest = place;
            ms = took;
        }
        const found = slowest orelse {
            hitch.held_up = true;
            hitch.again_ms = again.at(hitch.place).?.ms();
            return;
        };
        place = hitch.first_place;
        while (place <= hitch.last_place) : (place += 1) {
            const other = again.at(place).?;
            if (place != hitch.made_place and other.ms() < self.at(place).?.ms()) self.frames[@intCast(place % kept_frames)] = other.*;
        }
        if (again.slowestAt(found, ms)) |other| hitch.takeSlowest(other) else if (found != hitch.place) hitch.takeSlowest(&self.at(found).?.alone(found));
        hitch.ms = ms;
        hitch.usual_ms = hitch.before.expectedMs(self.at(found).?.drawn());
    }

    /// The hitch whose slowest frame is at `place`, when that took no more
    /// than `ms`.
    fn slowestAt(self: *const History, place: u64, ms: f64) ?*const Hitch {
        var back: u64 = 0;
        while (self.hitchBack(back)) |hitch| : (back += 1) if (hitch.place == place) return if (hundredths(@intFromFloat(hitch.ms * std.time.ns_per_ms)) <= hundredths(@intFromFloat(ms * std.time.ns_per_ms))) hitch else null;
        return null;
    }

    /// Whether one of the `count` frames from `place` on is in a hitch that
    /// the game had no part in.
    pub fn heldUpIn(self: *const History, place: u64, count: u64) bool {
        var back: u64 = 0;
        while (self.hitchBack(back)) |hitch| : (back += 1) {
            if (hitch.held_up and hitch.first_place < place + count and hitch.last_place >= place) return true;
        }
        return false;
    }

    /// Places still kept: `[first, total)`.
    pub fn first(self: *const History) u64 {
        return self.total -| kept_frames;
    }

    /// The frame at `place`, or null when it is not kept (any more).
    pub fn at(self: *const History, place: u64) ?*const Frame {
        if (place < self.first() or place >= self.total) return null;
        return &self.frames[@intCast(place % kept_frames)];
    }

    /// The kept frame the Session gave this number. The numbers start again at
    /// every Play and every level, so several can have it: the newest stutter
    /// before any other, for that is the one whose number somebody was told.
    pub fn placeOf(self: *const History, number: u64) ?u64 {
        var back: u64 = 0;
        while (self.hitchBack(back)) |hitch| : (back += 1) if (hitch.number == number) return hitch.place;
        var place = self.total;
        while (place > self.first()) {
            place -= 1;
            if (self.at(place).?.number == number) return place;
        }
        return null;
    }

    pub fn latest(self: *const History) ?*const Frame {
        return if (self.total == 0) null else self.at(self.total - 1);
    }

    /// Hitch `back` places from the newest, while its frame is still kept.
    pub fn hitchBack(self: *const History, back: u64) ?*const Hitch {
        if (back >= @min(self.hitch_total, kept_hitches)) return null;
        const hitch = &self.hitches[@intCast((self.hitch_total - 1 - back) % kept_hitches)];
        return if (hitch.place < self.first()) null else hitch;
    }

    /// Whether the frames since `place` may have had more than the kept ones:
    /// there were others before them, and the oldest is not before `place`.
    pub fn moreHitches(self: *const History, place: u64) bool {
        if (self.hitch_total <= kept_hitches) return false;
        const oldest = self.hitchBack(kept_hitches - 1) orelse return false;
        return oldest.place >= place;
    }

    /// The hitch the frame at `place` is part of: the one it is the slowest
    /// frame of, before one that goes on around it.
    pub fn hitchAt(self: *const History, place: u64) ?*const Hitch {
        var around: ?*const Hitch = null;
        var back: u64 = 0;
        while (self.hitchBack(back)) |hitch| : (back += 1) {
            if (hitch.place == place) return hitch;
            if (around == null and place >= hitch.first_place and place <= hitch.last_place) around = hitch;
        }
        return around;
    }

    /// Column `index` of `kept_columns`, the newest last. Null before the
    /// history began.
    pub fn columnAt(self: *const History, index: usize) ?*const Column {
        if (self.total == 0) return null;
        const newest = (self.total - 1) / column_frames;
        const back = kept_columns - 1 - index;
        return if (back > newest) null else &self.columns[@intCast((newest - back) % kept_columns)];
    }

    /// Seconds between the frame at `place` and the newest one.
    pub fn secondsAgo(self: *const History, place: u64) f64 {
        const frame = self.at(place) orelse return 0;
        return @as(f64, @floatFromInt(self.latest().?.at_ms -| frame.at_ms)) / 1000;
    }

    /// Seconds from the frame at `place`, or the first one kept after it, to
    /// the newest.
    pub fn secondsSince(self: *const History, place: u64) f64 {
        return self.secondsAgo(@max(place, self.first()));
    }

    /// The slowest frame of each two seconds from `place` on, in milliseconds.
    pub fn slowestSince(self: *const History, allocator: Allocator, place: u64) error{OutOfMemory}![]const f64 {
        const from = @max(place, self.first());
        const slowest = try allocator.alloc(f64, @intCast(std.math.divCeil(u64, self.total -| from, column_frames) catch unreachable));
        @memset(slowest, 0);
        var next = from;
        while (next < self.total) : (next += 1) {
            const column = &slowest[@intCast((next - from) / column_frames)];
            column.* = @max(column.*, self.at(next).?.ms());
        }
        return slowest;
    }

    /// What a frame takes of late, with a picture in it or without.
    pub fn usualMs(self: *const History, drawn: bool) f64 {
        return self.usual.expectedMs(drawn);
    }
};

/// The records of this frame, those since `seen`, the newest first.
const Fresh = struct {
    log: *const events.EventLog,
    seen: u64,
    back: usize = 0,

    fn next(self: *Fresh) ?*const events.Record {
        if (self.back == self.log.len) return null;
        const length = self.log.records.len;
        const record = &self.log.records[(self.log.head + length - 1 - self.back) % length];
        if (record.seq < self.seen) return null;
        self.back += 1;
        return record;
    }
};

/// Whether Play was pressed before this frame, not only resumed.
fn startsPlay(record: *const events.Record) bool {
    return record.kind == .play_state and record.frame == 0 and std.mem.indexOf(u8, record.detail(), "\"playing\"") != null;
}

fn playBegan(log: *const events.EventLog, seen: u64) bool {
    var fresh: Fresh = .{ .log = log, .seen = seen };
    while (fresh.next()) |record| if (startsPlay(record)) return true;
    return false;
}

/// True when Play began or a scene was loaded: what that makes is made once.
fn addEvents(hitch: *Hitch, log: *const events.EventLog, seen: u64) bool {
    var loaded = false;
    var spawned: Happened = .{ .kind = .spawn, .count = 0 };
    var destroyed: Happened = .{ .kind = .destroy, .count = 0 };
    var fresh: Fresh = .{ .log = log, .seen = seen };
    while (fresh.next()) |record| {
        switch (record.kind) {
            .play_state => if (startsPlay(record)) {
                loaded = true;
                hitch.add(.{ .kind = .play });
            },
            .scene_load => {
                loaded = true;
                hitch.add(.{ .kind = .scene, .name = .ofFile(textIn(record.detail(), "\"path\":\"") orelse textIn(record.detail(), "\"snapshot\":\"") orelse "") });
            },
            .script_error => hitch.add(.{ .kind = .script_error, .name = .ofRecord(record) }),
            .spawn => {
                spawned.count += 1;
                spawned.name = .ofRecord(record);
            },
            .destroy => {
                destroyed.count += 1;
                destroyed.name = .ofRecord(record);
            },
            else => {},
        }
    }
    if (spawned.count >= many_entities) hitch.add(spawned);
    if (destroyed.count >= many_entities) hitch.add(destroyed);
    return loaded;
}

/// The string after `key` in an event's detail.
fn textIn(detail: []const u8, key: []const u8) ?[]const u8 {
    const start = (std.mem.indexOf(u8, detail, key) orelse return null) + key.len;
    const end = std.mem.indexOfScalarPos(u8, detail, start, '"') orelse return null;
    return detail[start..end];
}

test {
    _ = @import("frame_history_tests.zig");
}
