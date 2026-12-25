//! **The effects that other files bring with them** (docs/EFFECTS.md -> "Ready
//! before the first one"): a bullet that a gun fires, a chest that a script
//! puts there, the cue of a hit, a step of a walk. None of them plays while
//! the level loads, but what may make them is there and says which file they
//! come from. Those files are read for the effects they name, and for the
//! files that they name in turn.
const std = @import("std");
const library_mod = @import("library.zig");
const ahead = @import("ahead.zig");
const event_name = @import("event_name.zig");
const cue_file = @import("../cues/cue_file.zig");
const asset_path = @import("../assets/asset_path.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Library = library_mod.Library;
const Value = std.json.Value;

/// What one look reads at most: bytes of a file and of all of them, names, how
/// many files may follow from one another, and how deep one is nested. A file
/// is a stranger's, and a level does not wait for it.
const most_bytes = 1 << 20;
const most_together = 8 << 20;
const most_names = 1024;
const most_follow = 4;
const most_nested = 48;

/// One look through what a level or a script may make or play. Each file is
/// read once in a level (`Library.looked`), however many looks lead to it: a
/// gun that fires ten bullets a frame starts a script ten times.
pub const Files = struct {
    library: *Library,
    left: usize = most_together,

    pub fn init(library: *Library) Files {
        return .{ .library = library };
    }

    /// What `text`, anything a component or a row holds, may bring: a prefab,
    /// a script, a state machine, an event that plays one.
    pub fn expectText(self: *Files, text: []const u8) void {
        self.textAt(text, 0);
    }

    /// The effect called `name` may play.
    pub fn expectEffect(self: *Files, name: []const u8) void {
        if (self.isNew(name, 0)) self.library.expect(name);
    }

    /// The cue called `name` may be played.
    pub fn expectCue(self: *Files, name: []const u8) void {
        self.cueAt(name, 0);
    }

    /// What the script file `path`, which says `script`, plays, makes or cues
    /// by a name that is written there: an effect, a prefab's path in quotes,
    /// `zigame.cue("slam")`.
    pub fn expectScript(self: *Files, path: []const u8, script: []const u8) void {
        if (self.isNew(path, 0)) self.scriptAt(script, 0);
    }

    /// The text of a prefab, a cue or a state machine.
    pub fn expectJson(self: *Files, text: []const u8) void {
        self.jsonAt(text, 0);
    }

    /// Whether nobody has looked at `name` in this level, `depth` files deep.
    fn isNew(self: *Files, name: []const u8, depth: u32) bool {
        const looked = &self.library.looked;
        if (name.len == 0) return false;
        if (looked.getPtr(name)) |before| {
            // So deep that what it names was left out, and now it is not.
            if (before.* < most_follow or depth >= before.*) return false;
            before.* = depth;
            return true;
        }
        if (looked.count() >= most_names) return false;
        const kept = self.library.allocator.dupe(u8, name) catch return false;
        looked.put(self.library.allocator, kept, depth) catch {
            self.library.allocator.free(kept);
            return false;
        };
        return true;
    }

    fn textAt(self: *Files, text: []const u8, depth: u32) void {
        if (event_name.read(text)) |event| return self.expectEffect(event.effect);
        if (cue_file.lookOf(text) == .prefab or std.mem.endsWith(u8, text, ".lua") or std.mem.endsWith(u8, text, ".states.json")) self.fileAt(text, depth);
    }

    fn cueAt(self: *Files, name: []const u8, depth: u32) void {
        var buffer: cue_file.PathBuffer = undefined;
        switch (cue_file.kindOf(name)) {
            .sound => {},
            .file => self.fileAt(cue_file.pathOf(&buffer, name) orelse return, depth),
            .prefab => self.shownAt(name, depth),
        }
    }

    /// What `effect` in a cue or a component names.
    fn shownAt(self: *Files, name: []const u8, depth: u32) void {
        switch (cue_file.lookOf(name)) {
            .prefab => self.fileAt(name, depth),
            .effect => self.expectEffect(name),
            .neither => {},
        }
    }

    fn fileAt(self: *Files, path: []const u8, depth: u32) void {
        if (depth > most_follow or self.library.root.len == 0 or !self.isNew(path, depth)) return;
        const allocator = self.library.allocator;
        const absolute = (asset_path.joinUnder(allocator, self.library.root, path) catch return) orelse return;
        defer allocator.free(absolute);
        // One that is not there or does not read says so when it is used.
        const text = std.Io.Dir.cwd().readFileAlloc(blocking_io.io(), absolute, allocator, .limited(@min(most_bytes, self.left))) catch return;
        defer allocator.free(text);
        self.left -= text.len;
        self.library.looked_into += 1;
        if (std.mem.endsWith(u8, path, ".lua")) self.scriptAt(text, depth + 1) else self.jsonAt(text, depth + 1);
    }

    fn jsonAt(self: *Files, text: []const u8, depth: u32) void {
        if (!mayName(text)) return;
        const parsed = std.json.parseFromSlice(Value, self.library.allocator, text, .{}) catch return;
        defer parsed.deinit();
        self.walk(&parsed.value, depth, 0);
    }

    /// Everything in a file that names an effect, or a file that may.
    fn walk(self: *Files, value: *const Value, depth: u32, nested: u32) void {
        if (nested > most_nested) return;
        switch (value.*) {
            .string => |text| self.textAt(text, depth),
            .array => |list| for (list.items) |*item| self.walk(item, depth, nested + 1),
            .object => |*object| {
                if (textIn(object, "effect")) |name| self.shownAt(name, depth);
                if (textIn(object, "do")) |action| if (textIn(object, "target")) |target| {
                    if (std.mem.eql(u8, action, "play_effect")) self.expectEffect(target);
                    if (std.mem.eql(u8, action, "cue")) self.cueAt(target, depth);
                };
                for (object.values()) |*item| self.walk(item, depth, nested + 1);
            },
            else => {},
        }
    }

    fn scriptAt(self: *Files, script: []const u8, depth: u32) void {
        ahead.expectPlayed(self.library, script);
        var from: usize = 0;
        while (std.mem.findPos(u8, script, from, "prefabs/")) |at| : (from = at + 1) {
            const path = quoted(script, at) orelse continue;
            if (cue_file.lookOf(path) == .prefab) self.fileAt(path, depth);
        }
        from = 0;
        while (std.mem.findPos(u8, script, from, "zigame.cue")) |at| : (from = at + 1) {
            const inside = std.mem.trimStart(u8, script[at + "zigame.cue".len ..], " \t\r\n(");
            if (inside.len == 0) return;
            if (inside[0] == '"' or inside[0] == '\'') self.cueAt(quoted(inside, 1) orelse continue, depth);
        }
    }
};

/// Whether `text` has a word in it without which it names no effect and no
/// file that may. A game without effects takes no prefab apart for them.
fn mayName(text: []const u8) bool {
    for ([_][]const u8{ "ffect", "cue", "prefab", ".lua", ".states.json" }) |word| {
        if (std.mem.find(u8, text, word) != null) return true;
    }
    return false;
}

/// The words between quotes that `at` lies in, or null.
fn quoted(text: []const u8, at: usize) ?[]const u8 {
    var first = at;
    while (first > 0 and text[first - 1] != '"' and text[first - 1] != '\'') : (first -= 1) {
        if (at - first > cue_file.max_name_len or text[first - 1] == '\n') return null;
    }
    if (first == 0) return null;
    const rest = text[at..@min(text.len, at + cue_file.max_name_len)];
    const long = std.mem.findScalar(u8, rest, text[first - 1]) orelse return null;
    return text[first .. at + long];
}

fn textIn(object: *const std.json.ObjectMap, key: []const u8) ?[]const u8 {
    return switch (object.get(key) orelse return null) {
        .string => |text| text,
        else => null,
    };
}
