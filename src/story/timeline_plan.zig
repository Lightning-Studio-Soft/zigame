//! **A time line laid out** (docs/STORY.md → "Time lines"): a file with every
//! time line inside it put in its place, keys grouped into tracks, and every
//! row told when it is on. What `timeline_eval.zig` reads, sixty times a second.
//!
//! An inner time line is unrolled here: its rows are moved to where they play
//! in the outer one and stretched by its speed, so nothing after this knows
//! there was more than one file. Rules worth knowing:
//!
//!   - an inner track touches nothing before its time line starts, holds its
//!     last value after, and has the field from then on;
//!   - while an inner time line with shots plays, its shots are the picture, in
//!     every turn of one that loops; when it is over the outer shot is on again;
//!   - a time line inside itself is refused, and so is one more than
//!     `max_depth` deep.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const file_mod = @import("timeline_file.zig");

const Allocator = std.mem.Allocator;
pub const File = file_mod.File;
pub const Diag = file_mod.Diag;
pub const Error = file_mod.ParseError;

/// How deep time lines go inside each other.
pub const max_depth: usize = 5;

/// The clock is a whole number of these a second, so the time a scrub asks for
/// and the time playing arrives at are the same number to the last bit.
pub const ticks_per_second: f64 = 60_000;

/// Where the files inside a file come from: the session's cache, or a test.
pub const Loader = struct {
    ctx: *anyopaque,
    /// The time line at `path`, read already; an error with `diag` saying why not.
    load: *const fn (ctx: *anyopaque, path: []const u8, diag: *Diag) Error!*const File,
};

/// A row and when it is on: from `on` until `until`, in the outer time line's
/// seconds. `row.at` is its own beginning in the same seconds, which is before
/// `on` when the time line it came from starts in the middle.
pub fn Placed(comptime Row: type) type {
    return struct {
        row: Row,
        on: f64,
        until: f64,
        /// Where it is written: which of the plan's `files`, and which row of the list there.
        file: u16 = 0,
        index: u32 = 0,

        pub fn isOn(self: *const @This(), time: f64) bool {
            return time >= self.on and time < self.until;
        }
    };
}

/// One stretch of keys for a field, from one file.
pub const Segment = struct {
    /// When it starts to hold the field; the top file's from the beginning of time.
    on: f64,
    /// When its own clock stops: it holds what it had then.
    until: f64,
    keys: []const file_mod.Key,
};

/// Every key of one field of one entity.
pub const Track = struct {
    entity: []const u8,
    /// The component's name, and the field's.
    component: []const u8,
    field: []const u8,
    /// Sorted by `on`; the last one that has started has the field.
    segments: []const Segment,
};

/// A clip row's neighbours on the same layer of the same character.
pub const ClipLink = struct {
    /// Its place in `Plan.clips`.
    before: ?u32 = null,
    /// When the next one starts.
    next: f64 = std.math.inf(f64),
};

pub const Plan = struct {
    arena_state: std.heap.ArenaAllocator,
    /// Every file it was made of, the top one first.
    files: []const []const u8 = &.{},
    length: f64 = 0,
    bars: ?f32 = null,
    hud: bool = false,
    shots: []const Placed(file_mod.Shot) = &.{},
    tracks: []const Track = &.{},
    clips: []const Placed(file_mod.Clip) = &.{},
    /// For each clip row: what the same character played before it, and when
    /// it plays something else.
    clip_links: []const ClipLink = &.{},
    sounds: []const Placed(file_mod.Sound) = &.{},
    music: []const Placed(file_mod.Music) = &.{},
    effects: []const Placed(file_mod.Effect) = &.{},
    events: []const Placed(file_mod.Event) = &.{},
    shakes: []const Placed(file_mod.Shake) = &.{},
    screens: []const Placed(file_mod.Screen) = &.{},
    lines: []const Placed(file_mod.Line) = &.{},
    fades: []const Placed(file_mod.Fade) = &.{},
    actors: []const Placed(file_mod.Actor) = &.{},
    talks: []const Placed(file_mod.Talk) = &.{},
    /// Everybody its rows name.
    names: Names = .{},
    /// Every screen its rows name, once each.
    screen_names: std.StringArrayHashMapUnmanaged(void) = .empty,

    pub fn deinit(self: *Plan) void {
        // The plan itself lives on its own arena.
        var arena_state = self.arena_state;
        arena_state.deinit();
    }

    /// The shot called `name`, or null.
    pub fn findShot(self: *const Plan, name: []const u8) ?*const Placed(file_mod.Shot) {
        if (name.len == 0) return null;
        for (self.shots) |*shot| if (std.mem.eql(u8, shot.row.name, name)) return shot;
        return null;
    }

    /// When the camera is given back to the player: the start of a last shot
    /// that is the game's own camera, or the end.
    pub fn handBack(self: *const Plan) f64 {
        return if (self.handsBack()) self.shots[self.shots.len - 1].on else self.length;
    }

    /// Whether it gives the camera back itself, before it is over.
    pub fn handsBack(self: *const Plan) bool {
        return self.shots.len > 0 and self.shots[self.shots.len - 1].row.givesBack();
    }
};

/// Where a file plays in the time line it is laid out for.
const Place = struct {
    /// Outer seconds when it starts, and its own seconds then.
    start: f64 = 0,
    from: f64 = 0,
    speed: f64 = 1,
    /// Outer seconds when it is over.
    until: f64 = std.math.inf(f64),
    /// The file the plan is made for.
    top: bool = false,

    fn outer(self: Place, at: f64) f64 {
        return self.start + (at - self.from) / self.speed;
    }
};

/// Lay out the time line `file` (from `path`), with every one inside it. The
/// result owns everything it points at; `deinit` frees it.
pub fn build(allocator: Allocator, loader: Loader, path: []const u8, file: *const File, diag: *Diag) Error!*Plan {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();
    var builder: Builder = .{ .arena = arena, .loader = loader, .diag = diag };
    const length = try builder.lengthOf(path, file, 0);
    if (length > file_mod.max_length) return builder.refuse("it is {d:.0} seconds long; at most {d:.0} are played", .{ length, file_mod.max_length });
    try builder.add(path, file, .{ .until = length, .top = true });
    const plan = try arena.create(Plan);
    plan.* = .{ .arena_state = undefined, .length = length, .bars = file.bars, .hud = file.hud };
    plan.files = try builder.files.toOwnedSlice(arena);
    plan.tracks = try builder.groupKeys();
    var seen: usize = 0;
    for (builder.shots.items) |shot| {
        if (shot.until == never) continue;
        builder.shots.items[seen] = shot;
        seen += 1;
    }
    builder.shots.shrinkRetainingCapacity(seen);
    inline for (placed_lists) |list| {
        const rows = try @field(builder, list).toOwnedSlice(arena);
        sortByStart(@TypeOf(rows[0]), rows);
        if (@TypeOf(rows[0]) == Placed(file_mod.Talk)) partTalks(rows, length);
        @field(plan, list) = rows;
    }
    try linkClips(arena, plan);
    try nameEverybody(arena, plan);
    // Last: everything above allocated through it.
    plan.arena_state = arena_state;
    return plan;
}

/// The lists laid out row by row; keys become tracks instead.
const placed_lists = .{ "shots", "clips", "sounds", "music", "effects", "events", "shakes", "screens", "lines", "fades", "actors", "talks" };

fn sortByStart(comptime Row: type, rows: []Row) void {
    std.sort.block(Row, rows, {}, struct {
        fn earlier(_: void, first: Row, second: Row) bool {
            return first.on < second.on;
        }
    }.earlier);
}

/// The clock stands still on a conversation a tick after it began: so each of
/// them has a tick of its own, and the end none of them.
fn partTalks(talks: []Placed(file_mod.Talk), length: f64) void {
    var next: f64 = 0;
    for (talks) |*talk| {
        const tick = @max(@round(talk.on * ticks_per_second), next);
        talk.on = tick / ticks_per_second;
        next = tick + 1;
    }
    // A hair less than the length, which may lie between two ticks.
    var last = @ceil(length * ticks_per_second - 1e-3) - 1;
    var index = talks.len;
    while (index > 0) : (last -= 1) {
        index -= 1;
        if (@round(talks[index].on * ticks_per_second) <= last) return;
        talks[index].on = @max(last, 0) / ticks_per_second;
    }
}

fn linkClips(arena: Allocator, plan: *Plan) Error!void {
    const links = try arena.alloc(ClipLink, plan.clips.len);
    var last: std.StringHashMapUnmanaged(u32) = .empty;
    for (plan.clips, links, 0..) |*clip, *link, index| {
        const track = try std.fmt.allocPrint(arena, "{s}\x00{s}", .{ clip.row.entity, clip.row.layer });
        const known = try last.getOrPut(arena, track);
        link.* = .{ .before = if (known.found_existing) known.value_ptr.* else null };
        if (link.before) |before| links[before].next = clip.on;
        known.value_ptr.* = @intCast(index);
    }
    plan.clip_links = links;
}

/// Collect the names of the entities the rows are about.
fn nameEverybody(arena: Allocator, plan: *Plan) Error!void {
    for (plan.tracks) |track| {
        try plan.names.add(arena, track.entity);
        // A key may set a field that holds an entity, by its name.
        for (track.segments) |segment| for (segment.keys) |key| {
            if (key.value == .text) try plan.names.add(arena, key.value.text);
        };
    }
    for (plan.shots) |*shot| try plan.names.addShot(arena, &shot.row);
    inline for (.{ "clips", "sounds", "effects", "events", "lines" }) |list| {
        for (@field(plan, list)) |placed| try plan.names.add(arena, placed.row.entity);
    }
    for (plan.actors) |actor| try plan.names.add(arena, actor.row.name);
    for (plan.screens) |screen| try plan.screen_names.put(arena, screen.row.screen, {});
}

/// The names of the entities a file is about, and which lengths they have: most
/// of a world's names are passed over by theirs.
pub const Names = struct {
    list: std.StringArrayHashMapUnmanaged(void) = .empty,
    lengths: u64 = 0,

    pub fn add(self: *Names, arena: Allocator, name: []const u8) Allocator.Error!void {
        // The world's own names are cut at this length, so a longer one is nobody's.
        if (name.len == 0 or name.len > world_mod.Name.max_len) return;
        try self.list.put(arena, name, {});
        self.lengths |= lengthBit(name.len);
    }

    /// Everybody a shot is of.
    pub fn addShot(self: *Names, arena: Allocator, shot: *const file_mod.Shot) Allocator.Error!void {
        for ([_][]const u8{ shot.on, shot.over, shot.look_at, shot.focus }) |name| try self.add(arena, name);
        for (shot.frame) |name| try self.add(arena, name);
        if (!shot.isGame()) try self.add(arena, shot.camera);
    }

    /// Which of them `name` is, or null.
    pub fn indexOf(self: *const Names, name: []const u8) ?usize {
        if (self.lengths & lengthBit(name.len) == 0) return null;
        return self.list.getIndex(name);
    }

    pub fn count(self: *const Names) usize {
        return self.list.count();
    }

    fn lengthBit(length: usize) u64 {
        return @as(u64, 1) << @intCast(@min(length, 63));
    }
};

/// The end of a shot that is not seen at all: another has the picture all the while.
const never = -std.math.inf(f64);

const PlacedKeys = struct { target: file_mod.Key, segment: Segment };

const Builder = struct {
    arena: Allocator,
    loader: Loader,
    diag: *Diag,
    /// The files being laid out, outermost first.
    chain: [max_depth][]const u8 = undefined,
    depth: usize = 0,
    /// Every row laid out so far, and every turn of a time line inside another.
    rows: usize = 0,
    /// The row of `timelines` being laid out, for whoever has to say which.
    inner: ?struct { file: []const u8, index: usize } = null,
    files: std.ArrayList([]const u8) = .empty,
    /// How long each is.
    lengths: std.StringHashMapUnmanaged(f64) = .empty,
    keys: std.ArrayList(PlacedKeys) = .empty,
    shots: std.ArrayList(Placed(file_mod.Shot)) = .empty,
    clips: std.ArrayList(Placed(file_mod.Clip)) = .empty,
    sounds: std.ArrayList(Placed(file_mod.Sound)) = .empty,
    music: std.ArrayList(Placed(file_mod.Music)) = .empty,
    effects: std.ArrayList(Placed(file_mod.Effect)) = .empty,
    events: std.ArrayList(Placed(file_mod.Event)) = .empty,
    shakes: std.ArrayList(Placed(file_mod.Shake)) = .empty,
    screens: std.ArrayList(Placed(file_mod.Screen)) = .empty,
    lines: std.ArrayList(Placed(file_mod.Line)) = .empty,
    fades: std.ArrayList(Placed(file_mod.Fade)) = .empty,
    actors: std.ArrayList(Placed(file_mod.Actor)) = .empty,
    talks: std.ArrayList(Placed(file_mod.Talk)) = .empty,

    fn refuse(self: *Builder, comptime format: []const u8, args: anytype) Error {
        self.diag.set(format, args);
        return error.InvalidField;
    }

    fn add(self: *Builder, path: []const u8, file: *const File, place: Place) Error!void {
        for (self.chain[0..self.depth]) |outer| {
            if (std.mem.eql(u8, outer, path)) return self.refuse("{s} plays inside itself", .{path});
        }
        if (self.depth == max_depth) return self.tooDeep(path);
        self.chain[self.depth] = path;
        self.depth += 1;
        defer self.depth -= 1;
        const number = for (self.files.items, 0..) |known, number| {
            if (std.mem.eql(u8, known, path)) break number;
        } else self.files.items.len;
        if (number == self.files.items.len) try self.files.append(self.arena, try self.arena.dupe(u8, path));

        // One with nothing in it goes round as often as any other.
        self.rows += if (place.top) 0 else 1;
        inline for (file_mod.lists) |list| self.rows += @field(file, list).len;
        if (self.rows > file_mod.max_rows) return self.tooMany();

        try self.addShots(file, @intCast(number), place);
        try self.addKeys(file, place);
        inline for (placed_lists) |list| {
            if (comptime !std.mem.eql(u8, list, "shots")) try self.addRows(list, file, @intCast(number), place);
        }
        const outer = self.inner;
        defer self.inner = outer;
        for (file.timelines, 0..) |row, index| {
            self.inner = .{ .file = path, .index = index };
            try self.addInner(row, place);
        }
    }

    fn tooMany(self: *Builder) Error {
        const limit = "there are more than {d} rows, every turn of one that loops counted";
        const row = self.inner orelse return self.refuse(limit, .{file_mod.max_rows});
        if (std.mem.eql(u8, row.file, self.chain[0])) return self.refuse("timelines[{d}]: with this one " ++ limit, .{ row.index, file_mod.max_rows });
        return self.refuse("{s}: timelines[{d}]: with this one " ++ limit, .{ row.file, row.index, file_mod.max_rows });
    }

    fn tooDeep(self: *Builder, path: []const u8) Error {
        return self.refuse("time lines go more than {d} deep inside each other ({s})", .{ max_depth, path });
    }

    /// The time line a row puts inside another.
    fn load(self: *Builder, row: *const file_mod.Inner) Error!*const File {
        return self.loader.load(self.loader.ctx, row.timeline, self.diag) catch |err| {
            if (err == error.OutOfMemory) return err;
            var reason: Diag = self.diag.*;
            return self.refuse("{s}: {s}", .{ row.timeline, reason.message() });
        };
    }

    /// When a time line is over: when it says so, or when the last thing in it is,
    /// the time lines inside it too. One that loops with no `for` goes on for as
    /// long as there is anything else. `deep` is how many it is inside.
    fn lengthOf(self: *Builder, path: []const u8, file: *const File, deep: usize) Error!f64 {
        // Every conversation needs a tick (`partTalks`).
        const talking = @as(f64, @floatFromInt(file.talks.len)) / ticks_per_second;
        if (file.length) |length| return @max(length, talking);
        if (self.lengths.get(path)) |known| return known;
        if (deep == max_depth) return self.tooDeep(path);
        try self.lengths.put(self.arena, path, being_worked_out);
        var last = file_mod.lastMoment(file);
        if (file.talks.len > 0) last = @max(last, file.talks[file.talks.len - 1].at + talking);
        for (file.timelines) |*row| {
            if (self.lengths.get(row.timeline)) |known| if (known == being_worked_out) {
                if (deep == 0) return self.refuse("{s} plays inside itself", .{row.timeline});
                return self.refuse("{s}: {s} plays inside itself", .{ path, row.timeline });
            };
            if (row.@"for" != null or row.loop) continue;
            const inner = try self.lengthOf(row.timeline, try self.load(row), deep + 1);
            last = @max(last, row.at + @max(inner - row.from, 0) / row.speed);
        }
        try self.lengths.put(self.arena, path, last);
        return last;
    }

    /// The length of a time line that holds the one asked about.
    const being_worked_out: f64 = -1;

    fn addInner(self: *Builder, row: file_mod.Inner, place: Place) Error!void {
        const start = place.outer(row.at);
        if (start < place.start or start >= place.until) return;
        const file = try self.load(&row);
        const speed = place.speed * row.speed;
        const length = try self.lengthOf(row.timeline, file, self.depth);
        const once = @max(length - row.from, 0) / speed;
        const until = @min(place.until, if (row.@"for") |seconds| start + seconds / place.speed else start + once);
        const first_shot = self.shots.items.len;
        var from = start;
        var inner: Place = .{ .start = start, .from = row.from, .speed = speed, .until = until };
        while (row.loop) {
            // Too short to repeat: the rows would never end.
            if (once < 0.01) return self.refuse("{s} is too short to loop", .{row.timeline});
            inner.until = @min(until, from + once);
            try self.add(row.timeline, file, inner);
            from += once;
            if (from >= until - 1e-9) break;
            inner.start = from;
        } else try self.add(row.timeline, file, inner);
        try self.coverOthers(first_shot);
    }

    /// The shots from `first` on are those of a time line inside another, all its turns:
    /// for as long as they follow each other nobody else's is seen.
    fn coverOthers(self: *Builder, first: usize) Error!void {
        const count = self.shots.items.len;
        if (count == first) return;
        sortByStart(Placed(file_mod.Shot), self.shots.items[first..]);
        var from = self.shots.items[first].on;
        var until = self.shots.items[first].until;
        for (first + 1..count) |index| {
            const next = self.shots.items[index];
            if (next.on > until + 1e-6) {
                try self.cover(first, from, until);
                from = next.on;
            }
            until = @max(until, next.until);
        }
        try self.cover(first, from, until);
    }

    /// None of the shots before `first` is seen between two moments. The one that is on
    /// at the second comes back then, its own clock running all along.
    fn cover(self: *Builder, first: usize, from: f64, until: f64) Error!void {
        var back: ?usize = null;
        for (self.shots.items[0..first], 0..) |*other, index| {
            if (other.on >= from and other.on < until) {
                other.on = until;
                other.row.blend = 0;
                if (other.until <= until) other.until = never;
            }
            if (other.on > until or other.until <= until) continue;
            if (back == null or other.on >= self.shots.items[back.?].on) back = index;
        }
        var again = self.shots.items[back orelse return];
        // One that starts right there needs nothing.
        if (again.on == until) return;
        again.on = until;
        again.row.blend = 0;
        try self.shots.append(self.arena, again);
    }

    fn addShots(self: *Builder, file: *const File, number: u16, place: Place) Error!void {
        for (file.shots, 0..) |shot, index| {
            const next = if (index + 1 < file.shots.len) place.outer(file.shots[index + 1].at) else place.until;
            const start = place.outer(shot.at);
            const until = @min(next, place.until);
            if (until <= place.start or start >= place.until) continue;
            var row = shot;
            row.at = start;
            row.blend = shot.blend / place.speed;
            // The whole shot, when it does not say: known only now.
            row.seconds = if (shot.seconds) |seconds| seconds / place.speed else @max(next - start, 0);
            try self.shots.append(self.arena, .{ .row = row, .on = @max(start, place.start), .until = until, .file = number, .index = @intCast(index) });
        }
    }

    fn addRows(self: *Builder, comptime list: []const u8, file: *const File, number: u16, place: Place) Error!void {
        const Row = std.meta.Child(@FieldType(File, list));
        for (@field(file, list), 0..) |written, index| {
            const start = place.outer(written.at);
            var row = written;
            row.at = start;
            var until = place.until;
            if (@hasField(Row, "for")) {
                const lasts: ?f64 = written.@"for";
                if (lasts) |seconds| {
                    until = @min(until, start + seconds / place.speed);
                } else if (Row == file_mod.Line) {
                    until = @min(until, start + file_mod.readingTime(written.text) / place.speed);
                }
                if (@FieldType(Row, "for") == f64) row.@"for" = written.@"for" / place.speed;
            }
            if (@hasField(Row, "fade")) row.fade = written.fade / place.speed;
            if (Row == file_mod.Clip) row.speed = @floatCast(written.speed * place.speed);
            // What happens once is told once: not when its moment was skipped
            // over. The end itself still counts, for the last thing in a file.
            if (start > place.until) continue;
            if (isMoment(Row)) {
                if (start < place.start) continue;
            } else if (until <= place.start and !(start >= place.start)) continue;
            try @field(self, list).append(self.arena, .{ .row = row, .on = @max(start, place.start), .until = until, .file = number, .index = @intCast(index) });
        }
    }

    /// Rows that are a moment, not a while.
    fn isMoment(comptime Row: type) bool {
        return Row == file_mod.Sound or Row == file_mod.Event or Row == file_mod.Talk;
    }

    /// A file's keys, a segment for each field they set.
    fn addKeys(self: *Builder, file: *const File, place: Place) Error!void {
        const keys = file.keys;
        // Fields are grouped by a map, so a thousand keys on a hundred fields
        // do not compare each with each.
        var groups: std.StringArrayHashMapUnmanaged(std.ArrayList(file_mod.Key)) = .empty;
        for (keys) |key| {
            const name = try std.fmt.allocPrint(self.arena, "{s}\x00{s}", .{ key.entity, key.field });
            const group = try groups.getOrPut(self.arena, name);
            if (!group.found_existing) group.value_ptr.* = .empty;
            var moved = key;
            moved.at = place.outer(key.at);
            try group.value_ptr.append(self.arena, moved);
        }
        for (groups.values()) |*group| {
            const rows = try group.toOwnedSlice(self.arena);
            try self.keys.append(self.arena, .{ .target = rows[0], .segment = .{
                .on = if (place.top) -std.math.inf(f64) else place.start,
                .until = place.until,
                .keys = rows,
            } });
        }
    }

    /// The segments of every file, a track for each field.
    fn groupKeys(self: *Builder) Error![]const Track {
        var groups: std.StringArrayHashMapUnmanaged(std.ArrayList(PlacedKeys)) = .empty;
        for (self.keys.items) |placed| {
            const name = try std.fmt.allocPrint(self.arena, "{s}\x00{s}", .{ placed.target.entity, placed.target.field });
            const group = try groups.getOrPut(self.arena, name);
            if (!group.found_existing) group.value_ptr.* = .empty;
            try group.value_ptr.append(self.arena, placed);
        }
        const tracks = try self.arena.alloc(Track, groups.count());
        for (groups.values(), tracks) |group, *track| {
            const target = group.items[0].target;
            const dot = std.mem.findScalar(u8, target.field, '.') orelse
                return self.refuse("the key of {s} at {d:.2} s sets \"{s}\"; a field is Component.field, like Transform.position", .{ target.entity, target.at, target.field });
            const segments = try self.arena.alloc(Segment, group.items.len);
            for (group.items, segments) |placed, *segment| segment.* = placed.segment;
            std.sort.block(Segment, segments, {}, struct {
                fn earlier(_: void, first: Segment, second: Segment) bool {
                    return first.on < second.on;
                }
            }.earlier);
            track.* = .{ .entity = target.entity, .component = target.field[0..dot], .field = target.field[dot + 1 ..], .segments = segments };
        }
        return tracks;
    }
};

test {
    _ = @import("timeline_plan_tests.zig");
}
