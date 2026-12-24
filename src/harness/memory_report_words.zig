//! The sentences of the memory report (`memory_report.zig`): what each thing
//! takes, and what to do about it. A coding agent and a person read the same
//! words, so each names the file or the script, the bytes, the reason, and in
//! the next step the setting or the line to change.
const std = @import("std");
const report = @import("memory_report.zig");
const frame_words = @import("frame_report_words.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Text = error{OutOfMemory}![]const u8;
const print = std.fmt.allocPrint;

const count = frame_words.count;
pub const nothing_measured = frame_words.nothing_measured;
pub const nothing_to_do = frame_words.nothing_to_do;

/// A picture this large has a copy of half its size that is worth a sentence.
const large_side = 1024;

/// Bytes as they are read: 812 MB, 3.4 MB, 62 KB, 0.
pub const Size = struct {
    bytes: u64,

    pub fn format(self: Size, writer: *Writer) Writer.Error!void {
        const kilobyte = 1024.0;
        const value: f64 = @floatFromInt(self.bytes);
        if (self.bytes == 0) return writer.writeByte('0');
        if (value < 999.5 * kilobyte) return writer.print("{d:.0} KB", .{@max(1, value / kilobyte)});
        if (value < 9.95 * kilobyte * kilobyte) return writer.print("{d:.1} MB", .{value / kilobyte / kilobyte});
        return writer.print("{d:.0} MB", .{value / kilobyte / kilobyte});
    }
};

pub fn size(bytes: u64) Size {
    return .{ .bytes = bytes };
}

/// What it takes more than it did, or less: +2.4 MB, -62 KB, and a dash for
/// what is not worth telling.
pub const Change = struct {
    grew: i64,

    pub fn format(self: Change, writer: *Writer) Writer.Error!void {
        if (@abs(self.grew) < report.smallest_growth) return writer.writeByte('-');
        try writer.print("{c}{f}", .{ @as(u8, if (self.grew < 0) '-' else '+'), size(@abs(self.grew)) });
    }
};

pub fn change(grew: i64) Change {
    return .{ .grew = grew };
}

/// What a kind is called at the head of its row.
pub fn kindName(kind: report.Kind) []const u8 {
    return switch (kind) {
        .textures => "textures",
        .models => "models",
        .sounds => "sounds",
        .scripts => "scripts",
        .physics => "physics",
        .entities => "entities",
        .picture => "the picture itself",
        .engine => "the engine's own",
    };
}

pub fn verdict(arena: Allocator, found: *const report.Report) Text {
    const told = try inOneBreath(arena, found);
    if (!found.no_card) return told;
    return print(arena, "{s} What the graphics card holds is not in it: nothing can be drawn here.", .{told});
}

fn inOneBreath(arena: Allocator, found: *const report.Report) Text {
    const where = try places(arena, found.room);
    if (found.over) {
        const beside = if (found.room.total() <= found.counted_bytes) "" else try print(arena, " With what the budget does not count it is {f}.", .{size(found.room.total())});
        return print(arena, "Too much memory: the game holds {f}, and the project's budget is {f}.{s}", .{ size(found.counted_bytes), size(found.budget_bytes.?), beside });
    }
    if (found.grows) {
        var bytes: u64 = 0;
        for (found.findings) |*finding| bytes +|= if (finding.growth) |growth| growth.bytes else 0;
        return print(arena, "It grew the whole time, by {f} in {s}. It holds {s}.", .{ size(bytes), try spanText(arena, found.findings[0].growth.?.seconds), where });
    }
    const bytes = found.budget_bytes orelse return print(arena, "It holds {s}.", .{where});
    if (found.room.total() <= bytes) return print(arena, "It holds {s}, within the project's budget of {f}.", .{ where, size(bytes) });
    // The picture's own memory and the physics are in the whole and in no budget.
    return print(arena, "It holds {s}. The project's budget of {f} counts {f} of it.", .{ where, size(bytes), size(found.counted_bytes) });
}

/// "812 MB: 780 MB on the graphics card and 32 MB of RAM".
fn places(arena: Allocator, room: report.Room) Text {
    if (room.beside == 0) return print(arena, "{f} on the graphics card", .{size(room.card)});
    if (room.card == 0) return print(arena, "{f}", .{size(room.beside)});
    return print(arena, "{f}: {f} on the graphics card and {f} of RAM", .{ size(room.total()), size(room.card), size(room.beside) });
}

/// What it takes, and on which side.
fn takes(arena: Allocator, room: report.Room) Text {
    if (room.beside == 0) return print(arena, "{f} of the graphics card's memory", .{size(room.card)});
    if (room.card == 0) return print(arena, "{f}", .{size(room.beside)});
    return print(arena, "{f}, {f} of it on the graphics card", .{ size(room.total()), size(room.card) });
}

/// ", 2.4 MB more than 9 seconds earlier".
fn growing(arena: Allocator, growth: ?report.Growth) Text {
    const grown = growth orelse return "";
    return print(arena, ", {f} more than {s} earlier", .{ size(grown.bytes), try spanText(arena, grown.seconds) });
}

/// "9 seconds", "4 minutes".
fn spanText(arena: Allocator, seconds: f64) Text {
    if (seconds >= 100) return print(arena, "{d:.0} minutes", .{seconds / 60});
    const whole: u64 = @intFromFloat(@round(@max(seconds, 1)));
    return print(arena, "{d} second{s}", .{ whole, plural(whole) });
}

fn plural(number: u64) []const u8 {
    return if (number == 1) "" else "s";
}

/// Whether `the chunks of Cave` are many: what is made for an entity is called
/// by what it is, then by whose.
fn isMany(held: *const report.Held) bool {
    if (held.is_file or !std.mem.startsWith(u8, held.name, "the ")) return false;
    var words = std.mem.tokenizeScalar(u8, held.name["the ".len..], ' ');
    return std.mem.endsWith(u8, words.next() orelse return false, "s");
}

/// What a thing takes and why, as one sentence or two.
pub fn what(arena: Allocator, held: *const report.Held, growth: ?report.Growth, of_run: bool) Text {
    const room = try takes(arena, held.room);
    const more = try growing(arena, growth);
    switch (held.about) {
        .none, .entities, .setting, .not_counted => {},
        .texture => |texture| {
            const shape = try pictureText(arena, &texture);
            const drawn = if (texture.drawn_px == 0) "" else if (of_run)
                try print(arena, ", never more than {d} pixels tall in this run", .{texture.drawn_px})
            else
                try print(arena, ", {d} pixels tall in the picture", .{texture.drawn_px});
            const rest = if (texture.part) |part| restWhat(part.why) else "";
            if (texture.pictures > 1) return print(arena, "The {d} pictures inside {s} take {s}{s}: the largest is {s}.{s}", .{ texture.pictures, held.name, room, more, shape, rest });
            return print(arena, "The texture {s} takes {s}{s}: {s}{s}.{s}", .{ held.name, room, more, shape, drawn, rest });
        },
        .model => |model| return print(arena, "The model {s} takes {s}{s}: {f} triangles.", .{ held.name, room, more, count(model.triangles) }),
        .sound => |sound| return print(arena, "The sound {s} takes {s}{s}: {s} of it, unpacked to be played at once.", .{ held.name, room, more, try lengthText(arena, sound.seconds) }),
        .shape => |shape| return print(arena, "What {s} is to walk on and bump into takes {s}{s}: {f} triangles.", .{ held.name, room, more, count(shape.triangles) }),
        .script => |script| {
            const on = if (script.who.len == 0) "" else if (script.copies > 1) try print(arena, " on {f} entities", .{count(script.copies)}) else try print(arena, " on {s}", .{script.who});
            const start = try print(arena, "The script {s}{s} keeps {s}{s}", .{ held.name, on, room, more });
            if (script.table.len == 0) return print(arena, "{s}, in many small tables and texts.", .{start});
            const most = if (script.copies > 1 and script.who.len != 0) try print(arena, " of {s}", .{script.who}) else "";
            if (script.is_text) return print(arena, "{s}: {f} of it in `{s}`{s}, which is text.", .{ start, size(script.table_bytes), script.table, most });
            return print(arena, "{s}: {f} of it in `{s}`{s}, which has {f} entr{s}.", .{ start, size(script.table_bytes), script.table, most, count(script.entries), if (script.entries == 1) "y" else "ies" });
        },
    }
    if (held.kind == .entities) return print(arena, "{f} entit{s} called {s} take{s} {s}{s}.", .{ count(held.count), if (held.count == 1) "y" else "ies", held.name, if (held.count == 1) "s" else "", room, more });
    const takes_or_take = if (isMany(held)) "take" else "takes";
    return print(arena, "{c}{s} {s} {s}{s}.", .{ if (held.is_file) held.name[0] else std.ascii.toUpper(held.name[0]), held.name[1..], takes_or_take, room, more });
}

/// "8192 x 8192 pixels, not compressed", "1024 x 1024 of its 8192 x 8192
/// pixels, compressed".
fn pictureText(arena: Allocator, texture: *const report.Texture) Text {
    const of_all = if (texture.part) |part| try print(arena, "{d} x {d} of its ", .{ part.width, part.height }) else "";
    return print(arena, "{s}{d} x {d} pixels, {s}compressed", .{ of_all, texture.width, texture.height, if (texture.compressed) "" else "not " });
}

/// Where the rest of a picture is that is here in part, as a sentence.
fn restWhat(why: report.Part.Why) []const u8 {
    return switch (why) {
        .coming => " More of it is on its way.",
        .budget => " The textures' budget keeps it small: the picture shows no more of it.",
        .blurred => " It is blurred: the textures' budget has no room for what the picture shows of it.",
        .card => " The graphics card takes no larger one.",
    };
}

/// The same in the few words a row has room for.
fn restNote(why: report.Part.Why) []const u8 {
    return switch (why) {
        .coming => ", more on its way",
        .budget => ", kept small by the textures' budget",
        .blurred => ", blurred: the textures' budget is full",
        .card => ", the largest this graphics card takes",
    };
}

/// "3 minutes 20 seconds", "4.2 seconds".
fn lengthText(arena: Allocator, seconds: f64) Text {
    if (seconds < 60) return print(arena, "{d:.1} seconds", .{seconds});
    const whole: u64 = @intFromFloat(@round(seconds));
    return print(arena, "{d} minute{s} {d} seconds", .{ whole / 60, plural(whole / 60), whole % 60 });
}

/// What to do about it. What grew the whole time may be meant to: a map that
/// is built, the last minute of a race. So it is asked, and how to find out.
pub fn next(arena: Allocator, held: *const report.Held, growth: ?report.Growth, longer: report.Longer) Text {
    if (growth == null) return smaller(arena, held);
    return print(arena, "{s}{s}", .{ try stopping(arena, held), try findingOut(arena, longer) });
}

/// What to do about something that grew, if it should have stopped.
fn stopping(arena: Allocator, held: *const report.Held) Text {
    switch (held.about) {
        .script => |script| {
            if (script.table.len == 0) return print(arena, "If it should have stopped growing by now, keep less in {s}: what can be worked out again need not be kept.", .{held.name});
            return print(arena, "If `{s}` should have stopped growing by now, take out of it what is not needed any more, in {s}.", .{ script.table, held.name });
        },
        .entities => return print(arena, "If their number should have stopped growing by now, destroy {s} when it is done with: give it a Lifetime, or call `zigame.world.destroy`.", .{held.name}),
        else => return smaller(arena, held),
    }
}

fn findingOut(arena: Allocator, longer: report.Longer) Text {
    return switch (longer) {
        .look_again => " To find out whether it stops, look again in a minute.",
        .run => |frames| print(arena, " To find out whether it stops, play longer: `zigame perf <dir> --memory --frames {d}` (`get_perf` with `memory` and `frames`).", .{frames}),
        .recording => " A longer recording tells whether it stops.",
        .none => "",
    };
}

/// How to have less of it.
fn smaller(arena: Allocator, held: *const report.Held) Text {
    switch (held.about) {
        .none, .not_counted => {},
        .texture => |texture| {
            if (texture.pictures == 1 and texture.compress_off and !texture.compressed) return print(arena, "Set `compress` to true in {s}.import.json: where a material wears it, it then takes a quarter, {f}.", .{ held.name, size(held.room.card / 4) });
            // Where the budget says how much of it is here, a smaller file
            // frees nothing: another picture has the room.
            if (texture.part) |part| switch (part.why) {
                .budget => return "Lower `rendering.textures.budget_mb` in project.json: all textures together then take less, and what the picture shows stays sharp as long as it fits.",
                .blurred => return "Raise `rendering.textures.budget_mb` in project.json if the graphics card has the room, or make the textures of this scene smaller: half the width and height is a quarter of the memory.",
                .coming, .card => {},
            };
            if (texture.pictures > 1) return print(arena, "Make the pictures inside {s} smaller where it is exported: half the width and height is a quarter of the memory.", .{held.name});
            const largest = @max(texture.width, texture.height);
            const here = texture.here();
            const enough = fittingSize(texture.drawn_px);
            if (texture.drawn_px != 0 and enough < largest) return print(arena, "Make {s} {d} pixels wide or tall at most, unless a player gets nearer to it: from this far it looks the same, and it takes {f}.", .{ held.name, enough, size(scaled(held.room.card, enough, @max(here[0], here[1]))) });
            if (largest > large_side) return print(arena, "Make {s} smaller: half the width and height is a quarter of the memory.", .{held.name});
            return print(arena, "Use {s} in fewer places, or leave it out of the scenes that do not show it.", .{held.name});
        },
        .model => return print(arena, "Give {s} fewer triangles where it is exported, or use a simpler model far away (a Lod).", .{held.name}),
        .sound => |sound| {
            const who = if (sound.who.len == 0) "the AudioSource that plays it" else try print(arena, "the AudioSource of {s}", .{sound.who});
            return print(arena, "Set `load` to stream on {s}: it is then read as it plays, and takes next to nothing.", .{who});
        },
        .shape => return print(arena, "Point the Collider's `mesh` at a simpler model than {s}, or make its `shape` convex or a box.", .{held.name}),
        .script => |script| {
            if (script.table.len == 0) return print(arena, "Keep less in {s}: what can be worked out again need not be kept.", .{held.name});
            return print(arena, "In {s}, keep less in `{s}`: what can be worked out again need not be kept.", .{ held.name, script.table });
        },
        .entities => return print(arena, "Have fewer of {s}: a ParticleEmitter or a Crowd draws many of one thing without an entity for each.", .{held.name}),
        .setting => |setting| return print(arena, "Lower {s}: it is made as large as that says.", .{setting}),
    }
    return print(arena, "Make it smaller: {s}.", .{held.name});
}

/// The smallest power of two that still has a texel for every pixel.
fn fittingSize(drawn_px: u32) u32 {
    var side: u32 = 64;
    while (side < drawn_px and side < 16384) side *= 2;
    return side;
}

fn scaled(bytes: u64, side: u32, largest: u32) u64 {
    const ratio = @as(f64, @floatFromInt(side)) / @as(f64, @floatFromInt(largest));
    return @intFromFloat(@as(f64, @floatFromInt(bytes)) * ratio * ratio);
}

/// What a thing is called in the tables: "Bullet x 3,400".
pub fn rowName(arena: Allocator, held: *const report.Held) Text {
    if (held.kind != .entities or held.count == 1) return held.name;
    return print(arena, "{s} x {f}", .{ held.name, count(held.count) });
}

/// What is said of it beside its bytes.
pub fn note(arena: Allocator, held: *const report.Held) Text {
    return switch (held.about) {
        .none, .entities, .setting => "",
        .not_counted => "this build does not count them",
        .texture => |texture| {
            const shape = try pictureText(arena, &texture);
            const rest = if (texture.part) |part| restNote(part.why) else "";
            if (texture.pictures > 1) return print(arena, "{d} pictures, the largest {s}{s}", .{ texture.pictures, shape, rest });
            return print(arena, "{s}{s}", .{ shape, rest });
        },
        .model => |model| print(arena, "{f} triangles", .{count(model.triangles)}),
        .sound => |sound| lengthText(arena, sound.seconds),
        .shape => |shape| print(arena, "{f} triangles to bump into", .{count(shape.triangles)}),
        .script => |script| if (script.table.len == 0) "" else if (script.is_text) print(arena, "`{s}`: text", .{script.table}) else print(arena, "`{s}`: {f} entr{s}", .{ script.table, count(script.entries), if (script.entries == 1) "y" else "ies" }),
    };
}
