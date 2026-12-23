//! The `player_settings` op's request and answer (docs/CONTROLS.md -> "The
//! player's own settings"). Re-exported from `ops/api.zig`.
const std = @import("std");
const api = @import("../api.zig");
const control_rows = @import("../../runtime/control_rows.zig");
const player_settings = @import("../../runtime/player_settings.zig");

/// What a player has their hands on.
pub const ControlDevice = player_settings.Device;

/// What becomes of the row that had an input already.
pub const ControlWay = control_rows.Way;

/// What goes back to how the game is.
pub const PlayerSettingsReset = enum { controls, options, all };

/// `player_settings`: how one player's own controls and options are, after
/// changing what the request names (all of it, or nothing with `refused`
/// saying why). In the person's own game, and while nothing
/// plays, it is the person's file beside the saves; in a run of the agent's or
/// a test, the run's own (`PlayerSettings.kept` says which).
pub const PlayerSettingsRequest = struct {
    /// Whose, from 1.
    player: u8 = 1,
    /// Put these back first: all controls (or `control` alone, on `device` or
    /// both), all options, or everything.
    reset: ?PlayerSettingsReset = null,
    /// An option (`look.mouse`, `text.size`) and the value it gets, as text.
    option: []const u8 = "",
    value: ?[]const u8 = null,
    /// A control: what the page calls it ("Jump") or an action in it (`jump`,
    /// `-Horizontal` for an axis action's other end).
    control: []const u8 = "",
    /// The input it gets: `J`, `Mouse2`, `west`, `righttrigger`; empty clears
    /// `slot` on `device`.
    input: ?[]const u8 = null,
    device: ?ControlDevice = null,
    /// 1 is what prompts show, 2 the other one.
    slot: u8 = 1,
    /// Another control has the input: null refuses and says whose it is.
    way: ?ControlWay = null,
    /// Press the control once instead of holding it.
    once: ?bool = null,
};

/// One row of the controls page.
pub const ControlRow = control_rows.View;

pub const PlayerOption = struct {
    name: []const u8,
    /// As `value` takes it back.
    value: []const u8,
    label: []const u8,
    /// What it can be: "on or off", "a number from 0.1 to 5".
    takes: []const u8,
    changed: bool,
};

/// Free it with `deinit`.
pub const PlayerSettings = struct {
    arena: *std.heap.ArenaAllocator,
    player: u8 = 1,
    /// Why the change was not made, in words; empty when it was, or when
    /// nothing was asked. The rest says how everything still is.
    refused: []const u8 = "",
    /// The file they are kept in; empty for a run's own, which are forgotten,
    /// and when `not_kept` has something to say.
    kept: []const u8 = "",
    /// Why what was changed last is not in the file: it could not be written.
    /// The change holds until the game ends.
    not_kept: []const u8 = "",
    controls: []const ControlRow = &.{},
    options: []const PlayerOption = &.{},
    /// While a game runs: the contexts that are on, and what every action of
    /// the game that is not at rest is doing at this frame ("charge: held 0.20
    /// of 0.30 s"), for whoever wants to know why one does not come.
    now: []const []const u8 = &.{},

    pub fn deinit(self: PlayerSettings) void {
        api.freeArena(self.arena);
    }
};
