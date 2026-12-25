//! **Which effects may play soon** (docs/EFFECTS.md -> "Ready before the first
//! one"): the names a script's text plays, found before it runs, and with
//! `ahead_files.zig` those of what it makes. A pipeline
//! takes a graphics driver tens of milliseconds, and a sheet of smoke as long
//! to unpack: that belongs to the time a level loads, not to the first blast
//! of a fight.
const std = @import("std");
const library_mod = @import("library.zig");
pub const files = @import("ahead_files.zig");
const ready = @import("ready.zig");

const Library = library_mod.Library;

/// How a script plays one: `zigame.effects.play("dust", self)`, or through a
/// local called `effects`.
const call = "effects.play";
/// The most effects one script's text is looked through for.
const most_calls = 256;

/// The words of one call: a name, or how a name begins when the script puts
/// it together (`"hit_" .. surface`).
pub const Named = struct {
    text: []const u8,
    begins: bool,
};

/// The calls in `script` that say what they play.
pub const Calls = struct {
    rest: []const u8,
    left: u32 = most_calls,

    pub fn next(self: *Calls) ?Named {
        while (self.left > 0) {
            const found = std.mem.find(u8, self.rest, call) orelse return null;
            self.rest = self.rest[found + call.len ..];
            self.left -= 1;
            if (nameAt(self.rest)) |named| return named;
        }
        return null;
    }
};

/// What stands at the start of `text`, after the bracket: `("dust"`.
fn nameAt(text: []const u8) ?Named {
    const inside = std.mem.trimStart(u8, text, " \t\r\n(");
    if (inside.len == 0 or (inside[0] != '"' and inside[0] != '\'')) return null;
    const end = std.mem.findScalar(u8, inside[1..], inside[0]) orelse return null;
    const name = inside[1..][0..end];
    if (name.len == 0 or name.len > 96) return null;
    for (name) |letter| if (letter < ' ' or letter == '\\') return null;
    const after = std.mem.trimStart(u8, inside[end + 2 ..], " \t\r\n");
    return .{ .text = name, .begins = std.mem.startsWith(u8, after, "..") };
}

/// Read what the script file `path`, which says `script`, plays, and what the
/// prefabs and the cues that it names play, so whoever draws can get ready for
/// it. Once in a level, however many run it.
pub fn expectIn(library: *Library, path: []const u8, script: []const u8) void {
    var looked: files.Files = .init(library);
    looked.expectScript(path, script);
}

/// Whether a script or the project's own Zig plays effects of ours: it says
/// `zigame.effects`, or `.effects` where it has given `zigame` a name of its
/// own. `game.effects` alone, and an `effects.play` of a module that the game
/// brings itself, are the game's.
pub fn callsOurs(text: []const u8) bool {
    if (std.mem.find(u8, text, "zigame.effects") != null) return true;
    if (std.mem.find(u8, text, ".effects") == null) return false;
    var from: usize = 0;
    while (std.mem.findPos(u8, text, from, "zigame")) |at| {
        from = at + "zigame".len;
        const before = if (at > 0) text[at - 1] else '\n';
        const after = if (from < text.len) text[from] else '\n';
        // `local engine = zigame`; never `zigame.require` or `"zigame_scene"`.
        if ((before == ' ' or before == '=') and std.mem.findScalar(u8, " \t\r\n;,)", after) != null) return true;
    }
    return false;
}

/// Read what `script` itself plays.
pub fn expectPlayed(library: *Library, script: []const u8) void {
    if (!callsOurs(script)) return;
    var calls: Calls = .{ .rest = script };
    while (calls.next()) |named| {
        if (!named.begins) {
            library.expect(named.text);
            continue;
        }
        for (&ready.all) |*one| if (std.mem.startsWith(u8, one.name, named.text)) library.expect(one.name);
        const own = library_mod.listFiles(library.allocator, library.root) catch continue;
        defer library_mod.freeNames(library.allocator, own);
        for (own) |file| if (std.mem.startsWith(u8, file, named.text)) library.expect(file);
    }
}

test {
    _ = @import("ahead_tests.zig");
    _ = @import("ahead_files_tests.zig");
}
