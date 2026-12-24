//! **What holds the memory?** One answer to it (docs/TESTING.md → "What holds
//! the memory?"): which file, script or thing of the world takes the most, on
//! the graphics card and in RAM, what goes on growing, and what to do about it
//! in words.
//!
//! `Facts` is what a session and its renderer hold, each thing by its name, at
//! one moment or at a few; `judge` makes the report. Nothing here asks a part
//! of the engine anything, so the order and the words are tested on numbers
//! written by hand.
const std = @import("std");
const words = @import("memory_report_words.zig");
const writers = @import("memory_report_write.zig");

const Allocator = std.mem.Allocator;

pub const writeText = writers.writeText;
pub const writeJson = writers.writeJson;
pub const JsonOptions = writers.JsonOptions;

/// What is kept, by what it is for.
pub const Kind = enum {
    textures,
    models,
    sounds,
    scripts,
    physics,
    /// The entities and their components.
    entities,
    /// What the renderer draws into and from: the shadow maps, the picture
    /// before its effects. The size of the window and the settings make it.
    picture,
    /// What every game has, and no file of the project is behind.
    engine,

    /// Whether `perf.memory_budget_mb` is held against it
    /// (`perf.MemoryCategory`).
    pub fn counted(self: Kind) bool {
        return switch (self) {
            .textures, .models, .sounds, .scripts, .entities => true,
            .physics, .picture, .engine => false,
        };
    }
};

pub const kind_count = @typeInfo(Kind).@"enum".field_names.len;

/// Bytes on the graphics card, and beside it in the computer's own memory.
pub const Room = struct {
    card: u64 = 0,
    beside: u64 = 0,

    pub fn total(self: Room) u64 {
        return self.card +| self.beside;
    }

    pub fn add(self: *Room, other: Room) void {
        self.card +|= other.card;
        self.beside +|= other.beside;
    }
};

/// The larger levels of a streamed picture are not here (docs/ASSETS.md →
/// "Streamed textures"): the size of the largest that is, and why.
pub const Part = struct {
    width: u32,
    height: u32,
    why: Why,

    pub const Why = enum {
        /// More of it is on its way.
        coming,
        /// The budget has no room for the rest, and the picture shows none of
        /// it.
        budget,
        /// The budget has no room for the rest, and the picture would show it.
        blurred,
        /// The graphics card takes no larger one.
        card,
    };
};

pub const Texture = struct {
    /// The whole picture's, whatever of it is here.
    width: u32 = 0,
    height: u32 = 0,
    /// Null: all of it is here.
    part: ?Part = null,
    /// Pictures it is made of: one, or those inside a model file.
    pictures: u32 = 1,
    compressed: bool = false,
    /// Its import settings say `"compress": false`.
    compress_off: bool = false,
    /// The largest it was drawn in any picture that was looked at, in pixels
    /// of height. 0: nobody looked.
    drawn_px: u32 = 0,

    /// How much of it is here, across and down.
    pub fn here(self: *const Texture) [2]u32 {
        return if (self.part) |part| .{ part.width, part.height } else .{ self.width, self.height };
    }
};

pub const Model = struct {
    triangles: u64 = 0,
};

pub const Sound = struct {
    seconds: f64 = 0,
    /// The entity whose AudioSource plays it.
    who: []const u8 = "",
};

/// The one table most of what a script keeps is in.
pub const Script = struct {
    /// Of the entities that run it, the one that keeps the most.
    entity: ?u32 = null,
    who: []const u8 = "",
    copies: u32 = 0,
    /// As the script writes it: `self.trail`. Empty: it is spread over many.
    table: []const u8 = "",
    table_bytes: u64 = 0,
    entries: u64 = 0,
    /// `table` is one long text.
    is_text: bool = false,
};

/// What a model is to walk on and bump into.
pub const Shape = struct {
    triangles: u64 = 0,
};

pub const Entities = struct {
    /// One of them.
    entity: ?u32 = null,
};

/// What is known of a thing, for its row and for what to do about it.
pub const About = union(enum) {
    /// The name says it all.
    none,
    texture: Texture,
    model: Model,
    sound: Sound,
    script: Script,
    shape: Shape,
    entities: Entities,
    /// Made as large as a setting says: "the `capacity` of its Crowd".
    setting: []const u8,
    /// It is there, and nobody knows how much it takes: its `room` is none.
    not_counted,
};

/// One thing that is kept.
pub const Held = struct {
    kind: Kind,
    /// A file of the project, or words for what has none: "the sun's shadows".
    name: []const u8,
    is_file: bool = true,
    room: Room,
    /// How many alike there are.
    count: u64 = 1,
    about: About = .none,
};

/// What was kept at one moment.
pub const Moment = struct {
    /// Seconds of the game, or of the clock when it is watched as it plays.
    seconds: f64 = 0,
    /// Which stretch of the game it is of: a scene load and a Stop begin
    /// another. From one to the next, more is what was loaded.
    epoch: u32 = 0,
    held: []const Held = &.{},
};

pub const Facts = struct {
    /// One, or a few with the oldest first.
    moments: []const Moment,
    /// They are of a run, which had its garbage collected before each.
    of_run: bool = false,
    /// What the project allows itself (`perf.memory_budget_mb`). Null: it
    /// does not say.
    budget_bytes: ?u64 = null,
    /// What that is held against, as the game's own monitor counts it. Null:
    /// the sum of the kinds it is for.
    counted_bytes: ?u64 = null,
    /// Nothing draws here, so nobody can say what the graphics card holds.
    no_card: bool = false,
    longer: Longer = .none,
};

/// What tells whether something that grew stops later.
pub const Longer = union(enum) {
    /// Another look at the game that is open.
    look_again,
    /// A run of so many frames.
    run: u32,
    /// A longer recording: a run of one ends where that does.
    recording,
    none,
};

/// What a thing grew by when it grew at every look, and no slower in the end.
pub const Growth = struct {
    bytes: u64,
    /// From the first of those looks to the last.
    seconds: f64,
    /// Bytes a minute, by the last two looks.
    a_minute: f64,
};

/// By how much a thing has to go on growing to lead.
pub const leading_bytes_a_minute = 1024 * 1024;
/// What grew by less than this share of what it did in the earlier half of
/// the looks is filling up. A steady growth is no smoother than this: a table
/// takes its room in steps.
const no_slower = 0.75;
/// A change smaller than this is not told.
pub const smallest_growth = 16 * 1024;
/// A thing is worth a sentence at this share of all there is.
const worth_saying = 0.05;
/// And at this many bytes: under it nothing has to be done about it.
pub const smallest_finding = 4 * 1024 * 1024;
pub const max_findings = 6;

/// One thing worth telling, with what to do about it.
pub const Finding = struct {
    kind: Kind,
    name: []const u8,
    entity: ?u32 = null,
    room: Room,
    growth: ?Growth = null,
    what: []const u8,
    next: []const u8,
};

/// A row of the tables.
pub const Row = struct {
    name: []const u8,
    kind: Kind,
    room: Room,
    /// Since the first moment. Negative: it takes less than it did.
    grew: i64 = 0,
    note: []const u8 = "",
    /// All of it is in `room`. False: some of it, or all, was not counted.
    counted: bool = true,

    /// What it takes in RAM. Null: nobody knows.
    pub fn ram(self: *const Row) ?u64 {
        return if (self.counted) self.room.beside else null;
    }

    pub fn total(self: *const Row) ?u64 {
        return if (self.counted) self.room.total() else null;
    }
};

pub const Report = struct {
    verdict: []const u8,
    /// Over `budget_bytes`.
    over: bool = false,
    /// Something grew the whole time, by `leading_bytes_a_minute` or more. It
    /// may fill up on purpose, and stop later than the last look.
    grows: bool = false,
    findings: []const Finding = &.{},
    room: Room = .{},
    /// What the budget is held against.
    counted_bytes: u64 = 0,
    budget_bytes: ?u64 = null,
    /// Between the first moment and the last. 0: there was one.
    seconds: f64 = 0,
    of_run: bool = false,
    /// The graphics card could not be asked (`Facts.no_card`).
    no_card: bool = false,
    /// Every kind that has anything, in `Kind`'s order.
    kinds: []const Row = &.{},
    /// By file, whatever it is for, the most first.
    files: []const Row = &.{},
    /// What no file is behind, the most first.
    others: []const Row = &.{},
    /// What grew since the first moment, the most first.
    grew: []const Row = &.{},

    /// What to look at first. Null: nothing stands out.
    pub fn culprit(self: *const Report) ?*const Finding {
        return if (self.findings.len == 0) null else &self.findings[0];
    }

    /// The verdict and the culprit in one breath.
    pub fn why(self: *const Report, arena: Allocator) error{OutOfMemory}![]const u8 {
        const first = self.culprit() orelse return self.verdict;
        return std.fmt.allocPrint(arena, "{s} {s}", .{ self.verdict, first.what });
    }

    pub fn next(self: *const Report) []const u8 {
        const first = self.culprit() orelse return words.nothing_to_do;
        return first.next;
    }
};

/// A thing at the last moment, and what became of it since the first.
const Traced = struct {
    held: *const Held,
    grew: i64,
    /// Only when it is enough to lead.
    growth: ?Growth,
};

/// What a thing grew by from one look to the next.
const Step = struct {
    bytes: u64,
    seconds: f64,

    /// Bytes a second over all of `steps`.
    fn rateOf(steps: []const Step) f64 {
        const all = sumOf(steps);
        return @as(f64, @floatFromInt(all.bytes)) / all.seconds;
    }

    fn sumOf(steps: []const Step) Step {
        var all: Step = .{ .bytes = 0, .seconds = 0 };
        for (steps) |*step| {
            all.bytes +|= step.bytes;
            all.seconds += step.seconds;
        }
        return all;
    }
};

/// Whether what grew by `steps`, the newest first, goes on growing: at every
/// look, and as fast in the later half of them as in the earlier. One step
/// cannot tell that from something that was loaded.
fn growthOf(steps: []const Step) ?Growth {
    if (steps.len < 2) return null;
    for (steps) |*step| if (step.bytes < smallest_growth or step.seconds <= 0) return null;
    const half = steps.len / 2;
    if (Step.rateOf(steps[0..half]) < Step.rateOf(steps[steps.len - half ..]) * no_slower) return null;
    const a_minute = Step.rateOf(steps[0..1]) * 60;
    if (a_minute < leading_bytes_a_minute) return null;
    const all = Step.sumOf(steps);
    return .{ .bytes = all.bytes, .seconds = all.seconds, .a_minute = a_minute };
}

/// Make the report. Everything in it is `arena`'s, or `facts`' own.
pub fn judge(arena: Allocator, facts: *const Facts) error{OutOfMemory}!Report {
    if (facts.moments.len == 0) return .{ .verdict = words.nothing_measured };
    const now = &facts.moments[facts.moments.len - 1];
    const first = &facts.moments[0];
    var report: Report = .{
        .verdict = "",
        .budget_bytes = facts.budget_bytes,
        .seconds = now.seconds - first.seconds,
        .of_run = facts.of_run,
        .no_card = facts.no_card,
    };
    for (now.held) |*held| {
        report.room.add(held.room);
        if (held.kind.counted()) report.counted_bytes +|= held.room.total();
    }
    if (facts.counted_bytes) |bytes| report.counted_bytes = bytes;
    report.over = if (facts.budget_bytes) |budget| budget > 0 and report.counted_bytes > budget else false;

    const traced = try trace(arena, facts);
    for (traced) |*thing| {
        if (thing.growth != null and canBeHelped(thing.held)) report.grows = true;
    }
    // A budget that is passed is passed whatever goes on growing.
    const lead: Lead = if (report.over) .size else if (report.grows) .growth else .size;
    report.findings = try findingsOf(arena, traced, facts, &report, lead);
    report.verdict = try words.verdict(arena, &report);
    report.kinds = try kindRows(arena, facts);
    try listRows(arena, traced, &report);
    return report;
}

/// Follow what there is now back through the moments before.
fn trace(arena: Allocator, facts: *const Facts) error{OutOfMemory}![]const Traced {
    const moments = facts.moments;
    const now = &moments[moments.len - 1];
    const Places = std.StringHashMapUnmanaged(u64);
    const before = try arena.alloc([kind_count]Places, moments.len - 1);
    for (before, moments[0 .. moments.len - 1]) |*places, *moment| {
        places.* = @splat(.empty);
        for (moment.held) |*held| {
            const slot = try places[@backingInt(held.kind)].getOrPutValue(arena, held.name, 0);
            slot.value_ptr.* +|= held.room.total();
        }
    }
    const traced = try arena.alloc(Traced, now.held.len);
    const steps = try arena.alloc(Step, before.len);
    for (traced, now.held) |*thing, *held| {
        thing.* = .{ .held = held, .grew = 0, .growth = null };
        if (moments.len < 2) continue;
        var last = held.room.total();
        var taken: usize = 0;
        var index = before.len;
        while (index > 0) {
            index -= 1;
            const earlier = before[index][@backingInt(held.kind)].get(held.name) orelse 0;
            const grown = last -| earlier;
            last = earlier;
            if (moments[index].epoch != now.epoch) continue;
            steps[taken] = .{ .bytes = grown, .seconds = moments[index + 1].seconds - moments[index].seconds };
            taken += 1;
        }
        thing.grew = difference(held.room.total(), last);
        if (!hasAnEnd(held)) thing.growth = growthOf(steps[0..taken]);
    }
    return traced;
}

/// Whether it takes a known size at most, however many looks that takes: the
/// levels of a picture come in one after the other.
fn hasAnEnd(held: *const Held) bool {
    return held.about == .texture;
}

fn difference(now: u64, before: u64) i64 {
    return std.math.cast(i64, @as(i128, now) - before) orelse std.math.maxInt(i64);
}

/// What the first finding is chosen by.
const Lead = enum { size, growth };

fn findingsOf(arena: Allocator, traced: []const Traced, facts: *const Facts, report: *const Report, lead: Lead) error{OutOfMemory}![]const Finding {
    var chosen: std.ArrayList(*const Traced) = .empty;
    const smallest = @max(@as(u64, @intFromFloat(@as(f64, @floatFromInt(report.room.total())) * worth_saying)), smallest_finding);
    for (traced) |*thing| {
        if (!canBeHelped(thing.held)) continue;
        if (thing.growth != null or thing.held.room.total() >= smallest) try chosen.append(arena, thing);
    }
    std.mem.sort(*const Traced, chosen.items, Order{ .lead = lead, .over = report.over }, Order.before);
    const findings = try arena.alloc(Finding, @min(chosen.items.len, max_findings));
    for (findings, chosen.items[0..findings.len]) |*finding, thing| finding.* = .{
        .kind = thing.held.kind,
        .name = thing.held.name,
        .entity = entityOf(&thing.held.about),
        .room = thing.held.room,
        .growth = thing.growth,
        .what = try words.what(arena, thing.held, thing.growth, facts.of_run),
        .next = try words.next(arena, thing.held, thing.growth, facts.longer),
    };
    return findings;
}

/// Whether there is something to do about it: not about the engine's own, and
/// not about what is only known to be there.
fn canBeHelped(held: *const Held) bool {
    return switch (held.kind) {
        .picture, .engine => false,
        else => held.is_file or switch (held.about) {
            .none, .not_counted => false,
            else => true,
        },
    };
}

fn entityOf(about: *const About) ?u32 {
    return switch (about.*) {
        .script => |script| script.entity,
        .entities => |entities| entities.entity,
        else => null,
    };
}

const Order = struct {
    lead: Lead,
    over: bool,

    fn before(self: Order, left: *const Traced, right: *const Traced) bool {
        // Only what the budget counts can bring it back under.
        if (self.over and left.held.kind.counted() != right.held.kind.counted()) return left.held.kind.counted();
        if (self.lead == .growth) {
            const first = left.growth orelse return false;
            const second = right.growth orelse return true;
            return first.a_minute > second.a_minute;
        }
        return left.held.room.total() > right.held.room.total();
    }
};

fn kindRows(arena: Allocator, facts: *const Facts) error{OutOfMemory}![]const Row {
    const now = roomsOf(&facts.moments[facts.moments.len - 1]);
    const first = roomsOf(&facts.moments[0]);
    var rows: std.ArrayList(Row) = .empty;
    for (&now, &first, 0..) |*there, *was, index| {
        const kind: Kind = @fromBackingInt(@as(@typeInfo(Kind).@"enum".tag_type, @intCast(index)));
        const counted = allCounted(&facts.moments[facts.moments.len - 1], kind);
        if (counted and there.total() == 0 and was.total() == 0) continue;
        try rows.append(arena, .{
            .name = words.kindName(kind),
            .kind = kind,
            .room = there.*,
            .grew = difference(there.total(), was.total()),
            .counted = counted,
        });
    }
    return rows.items;
}

fn allCounted(moment: *const Moment, kind: Kind) bool {
    for (moment.held) |*held| if (held.kind == kind and held.about == .not_counted) return false;
    return true;
}

fn roomsOf(moment: *const Moment) [kind_count]Room {
    var rooms: [kind_count]Room = @splat(.{});
    for (moment.held) |*held| rooms[@backingInt(held.kind)].add(held.room);
    return rooms;
}

/// The rows by file, by what has none, and by what grew. A model file has its
/// pictures, its triangles and its collision shape in one row.
fn listRows(arena: Allocator, traced: []const Traced, report: *Report) error{OutOfMemory}!void {
    var files: std.StringArrayHashMapUnmanaged(Row) = .empty;
    var others: std.ArrayList(Row) = .empty;
    for (traced) |*thing| {
        const held = thing.held;
        const note = try words.note(arena, held);
        const row: Row = .{ .name = try words.rowName(arena, held), .kind = held.kind, .room = held.room, .grew = thing.grew, .note = note, .counted = held.about != .not_counted };
        if (!held.is_file) {
            try others.append(arena, row);
            continue;
        }
        const slot = try files.getOrPut(arena, held.name);
        if (!slot.found_existing) {
            slot.value_ptr.* = row;
            continue;
        }
        const whole = slot.value_ptr;
        if (held.room.total() > whole.room.total()) whole.kind = held.kind;
        whole.room.add(held.room);
        whole.grew +|= thing.grew;
        if (note.len != 0) whole.note = if (whole.note.len == 0) note else try std.fmt.allocPrint(arena, "{s}, {s}", .{ whole.note, note });
    }
    const by_file = try arena.dupe(Row, files.values());
    std.mem.sort(Row, by_file, {}, larger);
    std.mem.sort(Row, others.items, {}, larger);
    report.files = by_file;
    report.others = others.items;

    var grew: std.ArrayList(Row) = .empty;
    for ([_][]const Row{ by_file, others.items }) |rows| {
        for (rows) |*row| if (row.grew >= smallest_growth) try grew.append(arena, row.*);
    }
    std.mem.sort(Row, grew.items, {}, grewMore);
    report.grew = grew.items;
}

fn larger(_: void, left: Row, right: Row) bool {
    return left.room.total() > right.room.total();
}

fn grewMore(_: void, left: Row, right: Row) bool {
    return left.grew > right.grew;
}

test {
    _ = @import("memory_report_tests.zig");
}
