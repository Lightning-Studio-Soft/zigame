//! **A game's menus read aloud** (docs/CONTROLS.md → "Read aloud"), for a
//! player who asked for it: once a frame the screen that has the input is
//! looked at (`ui/read_aloud.zig`), and what is new on it is said by the voice
//! the host gave this session (`runtime/voice.zig`) and written in the trace.
//!
//! It is for the ear alone. Nothing of it is in the world, and no script is
//! told whether anybody hears it. A run nobody plays says nothing aloud, but
//! its trace has the words: a play test reads what a player would hear.
const std = @import("std");
const button_run = @import("../ui/button_run.zig");
const ops_mod = @import("ops.zig");
const player_ops = @import("player_ops.zig");
const reader_mod = @import("../ui/read_aloud.zig");
const subtitles = @import("../project/subtitles.zig");
const subtitle_ops = @import("subtitle_ops.zig");
const ui = @import("../ui/mod.zig");
const voice_mod = @import("../runtime/voice.zig");

const Session = ops_mod.Session;

/// How much of what was said a row of the trace keeps.
const max_traced = 120;

pub const State = struct {
    reader: reader_mod.Reader = .{},
    /// Something was said that nobody has cut short.
    speaking: bool = false,
};

/// Whether whoever is at this machine hears the menus.
pub fn isOn(self: *Session) bool {
    return player_ops.onlooker(self).on(.read_aloud);
}

/// **Once a stepped frame**, with the screen that has the input as it was laid
/// out, after it had its input; null when none has it.
pub fn look(self: *Session, front: ?*const ui.Instance, nodes: []const ui.Node) void {
    if (self.resimulating) return;
    const state = &self.read_aloud;
    const instance = front orelse {
        // The menu is gone, and what it was saying with it.
        if (state.reader.screen != 0) clear(self);
        return pump(self);
    };
    if (!isOn(self)) {
        if (state.reader.screen != 0 or state.speaking) clear(self);
        return;
    }
    // Where one screen was another may be: the name goes into it as well.
    const id = std.hash.Wyhash.hash(@intFromPtr(instance), instance.name()) | 1;
    if (state.reader.look(&.{
        .id = id,
        .world = &instance.world,
        .nodes = nodes,
        .focus = instance.focus,
        .words = player_ops.words(self),
    })) |said| speak(self, instance.name(), said.words, said.when);
    pump(self);
}

/// **A line of the game's own** (`zigame.player.read_aloud`), for something to
/// be seen that no menu says. Nothing unless the player hears the menus.
pub fn tell(self: *Session, line: []const u8, when: voice_mod.When) void {
    if (self.resimulating or self.play_state == .stopped or !isOn(self)) return;
    var buffer: [ui.bindings.max_line + 1]u8 = undefined;
    var words: voice_mod.Line = .{};
    words.add(subtitle_ops.asRead(self, line, &buffer));
    speak(self, "", words.slice(), when);
}

/// Quiet, and what was said is forgotten: the menu is gone, the game stopped,
/// or the player turned it off.
pub fn clear(self: *Session) void {
    const state = &self.read_aloud;
    if (state.speaking) if (self.voice) |voice| voice.stop();
    state.* = .{};
}

/// The host's voice, or null as it goes.
pub fn setVoice(self: *Session, voice: ?voice_mod.Voice) void {
    if (voice == null) clear(self);
    self.voice = voice;
}

fn speak(self: *Session, screen: []const u8, words: []const u8, when: voice_mod.When) void {
    if (words.len == 0) return;
    const kept = subtitles.whole(words, max_traced);
    self.event_log.recordFmt(.read_aloud, null, screen, "{{\"text\":{f}}}", .{std.json.fmt(kept, .{})});
    if (!player_ops.isPersons(self) and !self.players.watched) return;
    const voice = self.voice orelse return;
    voice.say(words, when);
    self.read_aloud.speaking = true;
}

fn pump(self: *Session) void {
    if (!self.read_aloud.speaking) return;
    if (self.voice) |voice| voice.pump();
}

test {
    _ = @import("read_aloud_ops_tests.zig");
}
